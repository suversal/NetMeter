import Foundation

struct InterfaceSampleResult: Sendable {
    let now: Date
    let deltaUp: UInt64
    let deltaDown: UInt64
    let totalUpRate: Double
    let totalDownRate: Double
    let cumulative64: [String: IfStat]
    let bootTime: Int
    /// delta 包含延后核实的停机补算。实时速率、进程分配和本次连接只使用采样期间的增量。
    var startupGap = IfStat(ibytes: 0, obytes: 0)
    var liveUp: UInt64 { deltaUp >= startupGap.obytes ? deltaUp - startupGap.obytes : 0 }
    var liveDown: UInt64 { deltaDown >= startupGap.ibytes ? deltaDown - startupGap.ibytes : 0 }
}

/// 物理网卡采样器（在 Collector 后台串行队列上运行）
final class InterfaceSampler: @unchecked Sendable {
    private static let liveSyncToleranceBytes: UInt64 = 64 * 1024
    private static let coldBootToleranceBytes: UInt64 = 256 * 1024
    private static let sysctlQuantizationToleranceBytes: UInt64 = 4 * 1024

    private let sysctlProvider: @Sendable () -> [String: IfStat]
    private let netstatProvider: @Sendable () -> [String: IfStat]
    private let bootTimeProvider: @Sendable () -> Int
    private let nowProvider: @Sendable () -> Date

    private var prevSysctl: [String: IfStat] = [:]
    // 同一次启动里，某块网卡的 netstat 行可能缺失。低 32 位只能用来计增量。
    private enum ProvisionalBaseline {
        case saved(IfStat)
        case unknown
    }
    private var provisional: [String: ProvisionalBaseline] = [:]
    private(set) var cumulative64: [String: IfStat] = [:]
    private(set) var bootTime: Int
    private var lastSampleDate: Date
    private var hasSampledOnce = false
    private var ticksSinceNetstatSync = 0

    init(
        sysctlProvider: @escaping @Sendable () -> [String: IfStat] = { Counters.countedInterfaces() },
        netstatProvider: @escaping @Sendable () -> [String: IfStat] = {
            Counters.readNetstatBytes64().filter { Counters.isCounted($0.key) }
        },
        bootTimeProvider: @escaping @Sendable () -> Int = { Counters.bootTime() },
        nowProvider: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.sysctlProvider = sysctlProvider
        self.netstatProvider = netstatProvider
        self.bootTimeProvider = bootTimeProvider
        self.nowProvider = nowProvider
        self.bootTime = bootTimeProvider()
        self.lastSampleDate = nowProvider()
    }

    /// 将先读取的 64 位 netstat 快照推进对齐至紧随其后读取的 sysctl 快照时刻，彻底消除两次内核读取时间窗之间的重复计费
    private static func align64ToPostSysctl(netstatVal: UInt64, postSysctlVal: UInt64) -> UInt64 {
        let wrap: UInt64 = 1 << 32
        if postSysctlVal >= wrap {
            if postSysctlVal >= netstatVal {
                return postSysctlVal
            }
            return (netstatVal - postSysctlVal <= sysctlQuantizationToleranceBytes) ? netstatVal : postSysctlVal
        }
        // 包括第一次恰好在两次读取之间跨过 4 GiB 的情况。
        let lowNet = netstatVal & 0xFFFF_FFFF
        if postSysctlVal >= lowNet {
            return netstatVal &+ (postSysctlVal - lowNet)
        }
        if lowNet - postSysctlVal <= sysctlQuantizationToleranceBytes {
            return netstatVal
        }
        let wrapDelta = wrap - lowNet + postSysctlVal
        if wrapDelta <= 256 * 1024 * 1024 {
            return netstatVal &+ wrapDelta
        }
        return postSysctlVal
    }

    private static func alignTruthMap(
        rawTruth: [String: IfStat],
        postSysctl: [String: IfStat]
    ) -> [String: IfStat] {
        var aligned = rawTruth
        for (name, sStat) in postSysctl {
            if let tStat = rawTruth[name] {
                aligned[name] = IfStat(
                    ibytes: align64ToPostSysctl(netstatVal: tStat.ibytes, postSysctlVal: sStat.ibytes),
                    obytes: align64ToPostSysctl(netstatVal: tStat.obytes, postSysctlVal: sStat.obytes)
                )
            }
        }
        return aligned
    }

    /// 初始化基线：先读 netstat 64 位计数，再紧接读取 sysctl 建立同刻基线，消除双源时间差导致的启动双倍记账
    func initializeBaseline(savedBootTime: Int, savedIfLast: [String: [UInt64]]) -> (gapUp: UInt64, gapDown: UInt64) {
        bootTime = bootTimeProvider()
        let rawTruth = netstatProvider()
        let postSysctl = sysctlProvider()
        let truth = Self.alignTruthMap(rawTruth: rawTruth, postSysctl: postSysctl)
        prevSysctl = postSysctl
        cumulative64 = truth
        provisional.removeAll()
        lastSampleDate = nowProvider()
        hasSampledOnce = false
        ticksSinceNetstatSync = 0

        let sameBoot = savedBootTime > 0 && abs(bootTime - savedBootTime) < 120
        if sameBoot {
            // 两个来源都暂时缺行时同样保留原值，避免恢复后将旧网卡当作新插入的设备。
            for (name, values) in savedIfLast where truth[name] == nil && values.count == 2 {
                let saved = IfStat(ibytes: values[0], obytes: values[1])
                cumulative64[name] = saved
                provisional[name] = .saved(saved)
            }
        }
        for (name, raw) in postSysctl where cumulative64[name] == nil {
            cumulative64[name] = raw
            provisional[name] = .unknown
        }
        var gapUp: UInt64 = 0
        var gapDown: UInt64 = 0
        let tol = Self.coldBootToleranceBytes

        if sameBoot && !savedIfLast.isEmpty {
            for (name, cur) in truth {
                guard let vals = savedIfLast[name], vals.count == 2 else {
                    // 同一次开机新热插拔的物理网卡：直接建立当前基线
                    cumulative64[name] = cur
                    if prevSysctl[name] == nil {
                        prevSysctl[name] = cur
                    }
                    continue
                }
                let savedIn = vals[0]
                let savedOut = vals[1]

                if cur.ibytes >= savedIn {
                    gapDown &+= (cur.ibytes - savedIn)
                    cumulative64[name]?.ibytes = cur.ibytes
                } else if savedIn - cur.ibytes <= tol {
                    // sysctl/netstat 微小取整容差内，保持单调高水位不倒退
                    cumulative64[name]?.ibytes = savedIn
                } else {
                    // 同一次开机停机期间 USB/扩展坞网卡曾拔插重置归零，补齐重新插入后累计的字节并重置高水位
                    gapDown &+= cur.ibytes
                    cumulative64[name]?.ibytes = cur.ibytes
                }

                if cur.obytes >= savedOut {
                    gapUp &+= (cur.obytes - savedOut)
                    cumulative64[name]?.obytes = cur.obytes
                } else if savedOut - cur.obytes <= tol {
                    cumulative64[name]?.obytes = savedOut
                } else {
                    gapUp &+= cur.obytes
                    cumulative64[name]?.obytes = cur.obytes
                }
            }
        }
        return (gapUp, gapDown)
    }

    /// 首次拿到可信读数时，不把原本未知的高位计入流量。若确认设备重置，
    /// 从重置后的累计量中扣除等待期间已由 sysctl 计入的部分。
    private func reconcile(
        _ name: String, truth: IfStat, raw: IfStat?, sampleInterval: TimeInterval, hotplugLimit: UInt64
    ) -> (delta: IfStat, gap: IfStat) {
        let pending = provisional.removeValue(forKey: name)
        let old = cumulative64[name]
        let previous = prevSysctl[name]
        func component(_ key: KeyPath<IfStat, UInt64>) -> (delta: UInt64, next: UInt64, gap: UInt64) {
            let value = truth[keyPath: key]
            guard let original = old?[keyPath: key] else {
                let isNew = hasSampledOnce && raw != nil && value <= hotplugLimit
                return (isNew ? value : 0, value, 0)
            }
            func observedDelta() -> UInt64 {
                guard let prev = previous?[keyPath: key] else { return 0 }
                let now = raw?[keyPath: key] ?? (prev > UInt32.max ? value : value & 0xffff_ffff)
                if prev > now && prev - now <= Self.sysctlQuantizationToleranceBytes { return 0 }
                return Counters.delta(now, prev, dt: sampleInterval)
            }
            if case .unknown = pending { return (observedDelta(), value, 0) }
            if case .saved(let base) = pending, original >= base[keyPath: key] {
                let counted = original - base[keyPath: key]
                let remaining: UInt64
                if value >= original {
                    remaining = value - original
                } else if original - value <= Self.coldBootToleranceBytes {
                    return (0, original, 0)
                } else {
                    remaining = value > counted ? value - counted : 0
                }
                return (remaining, value, remaining - min(remaining, observedDelta()))
            }
            if value >= original { return (value - original, value, 0) }
            if original - value <= Self.liveSyncToleranceBytes { return (0, original, 0) }
            return (value, value, 0)
        }
        let input = component(\.ibytes)
        let output = component(\.obytes)
        cumulative64[name] = IfStat(ibytes: input.next, obytes: output.next)
        return (IfStat(ibytes: input.delta, obytes: output.delta), IfStat(ibytes: input.gap, obytes: output.gap))
    }

    func sample() -> InterfaceSampleResult {
        let now = nowProvider()
        let dt = max(0.05, now.timeIntervalSince(lastSampleDate))
        bootTime = bootTimeProvider()

        let periodicOrGapVerify = (hasSampledOnce && dt > 15.0) || (ticksSinceNetstatSync + 1 >= 60)
        var cur: [String: IfStat]
        var truth64: [String: IfStat]? = nil

        if periodicOrGapVerify {
            let rawTruth = netstatProvider()
            cur = sysctlProvider()
            if !rawTruth.isEmpty {
                truth64 = Self.alignTruthMap(rawTruth: rawTruth, postSysctl: cur)
            }
            ticksSinceNetstatSync = 0
        } else {
            cur = sysctlProvider()
            let hasCounterDrop = cur.contains { name, stat in
                guard let prev = prevSysctl[name] else { return false }
                return stat.ibytes < prev.ibytes || stat.obytes < prev.obytes
            }
            let hasNewInterface = hasSampledOnce && cur.keys.contains { prevSysctl[$0] == nil }
            if hasCounterDrop || hasNewInterface {
                let rawTruth = netstatProvider()
                // 重新采集紧随 netstat 之后的同刻 sysctl 快照，使 cumulative64 与 prevSysctl 锚定在同一物理时刻
                cur = sysctlProvider()
                if !rawTruth.isEmpty {
                    truth64 = Self.alignTruthMap(rawTruth: rawTruth, postSysctl: cur)
                }
                ticksSinceNetstatSync = 0
            } else {
                ticksSinceNetstatSync += 1
            }
        }

        let clampedDt = min(max(dt, 0.5), 15.0)
        let maxHotplugBytes = max(UInt64(256 * 1024 * 1024), UInt64(clampedDt * 3_125_000_000.0))

        var dUp: UInt64 = 0
        var dDown: UInt64 = 0
        var gap = IfStat(ibytes: 0, obytes: 0)

        if let truth64 {
            for (name, truth) in truth64 {
                let (delta, delayed) = reconcile(name, truth: truth, raw: cur[name], sampleInterval: dt, hotplugLimit: maxHotplugBytes)
                gap.ibytes &+= delayed.ibytes
                gap.obytes &+= delayed.obytes
                dDown &+= delta.ibytes
                dUp &+= delta.obytes
            }
        }

        // 某个接口缺行时仍按增量推进，不能用低位替换其它接口已有的完整基线。
        for (name, stat) in cur where truth64?[name] == nil {
            if let prev = prevSysctl[name] {
                let di = Counters.delta(stat.ibytes, prev.ibytes, dt: dt)
                let dout = Counters.delta(stat.obytes, prev.obytes, dt: dt)
                let oldCum = cumulative64[name] ?? prev
                let isResetIn = stat.ibytes < prev.ibytes && di == stat.ibytes
                let isResetOut = stat.obytes < prev.obytes && dout == stat.obytes
                let nextCumIn = isResetIn ? stat.ibytes : (oldCum.ibytes &+ di)
                let nextCumOut = isResetOut ? stat.obytes : (oldCum.obytes &+ dout)
                dDown &+= di
                dUp &+= dout
                cumulative64[name] = IfStat(ibytes: nextCumIn, obytes: nextCumOut)
            } else if cumulative64[name] == nil {
                dDown &+= (hasSampledOnce && stat.ibytes <= maxHotplugBytes) ? stat.ibytes : 0
                dUp &+= (hasSampledOnce && stat.obytes <= maxHotplugBytes) ? stat.obytes : 0
                cumulative64[name] = stat
                provisional[name] = .unknown
            }
        }

        prevSysctl = cur

        var upRate = 0.0
        var downRate = 0.0
        if hasSampledOnce && dt >= 0.15 && dt <= 15.0 {
            upRate = Double(dUp - gap.obytes) / dt
            downRate = Double(dDown - gap.ibytes) / dt
        }
        hasSampledOnce = true
        lastSampleDate = now

        return InterfaceSampleResult(
            now: now,
            deltaUp: dUp,
            deltaDown: dDown,
            totalUpRate: upRate,
            totalDownRate: downRate,
            cumulative64: cumulative64,
            bootTime: bootTime,
            startupGap: gap
        )
    }

    /// 系统唤醒后立即同步 64 位网卡基线，并将唤醒期间的真实增量安全返回
    func reconcileAfterWake() -> InterfaceSampleResult {
        lastSampleDate = Date.distantPast
        ticksSinceNetstatSync = 60
        return sample()
    }

    func discardUnverifiedHistory() {
        provisional = provisional.mapValues { _ in .unknown }
    }

    var verifiedBaselines: [String: [UInt64]] {
        ifLastDictionary.filter { provisional[$0.key] == nil }
    }

    var ifLastDictionary: [String: [UInt64]] {
        var result: [String: [UInt64]] = [:]
        for (name, stat) in cumulative64 {
            if case .unknown = provisional[name] { continue }
            result[name] = [stat.ibytes, stat.obytes]
        }
        return result
    }
}
