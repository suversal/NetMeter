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
    var liveUp: UInt64 { deltaUp - startupGap.obytes }
    var liveDown: UInt64 { deltaDown - startupGap.ibytes }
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
        if netstatVal < wrap {
            if postSysctlVal >= netstatVal {
                return postSysctlVal
            }
            return (netstatVal - postSysctlVal <= sysctlQuantizationToleranceBytes) ? netstatVal : postSysctlVal
        }
        // netstat >= 4 GiB 且 postSysctl 处于 32 位截断视图：仅对齐两次读取间新增的低 32 位正增量
        let lowNet = netstatVal & 0xFFFF_FFFF
        if postSysctlVal >= lowNet {
            return netstatVal &+ (postSysctlVal - lowNet)
        }
        if lowNet - postSysctlVal <= sysctlQuantizationToleranceBytes {
            return netstatVal
        }
        let wrapDelta = Counters.delta(postSysctlVal, lowNet, dt: 1.0)
        if prevIsHighHalf32(lowNet), wrapDelta <= 256 * 1024 * 1024 {
            return netstatVal &+ wrapDelta
        }
        return postSysctlVal
    }

    private static func prevIsHighHalf32(_ val: UInt64) -> Bool {
        val >= ((1 << 32) / 2)
    }

    private static func alignTruthMap(
        rawTruth: [String: IfStat],
        postSysctl: [String: IfStat]
    ) -> [String: IfStat] {
        if rawTruth.isEmpty { return postSysctl }
        var aligned = rawTruth
        for (name, sStat) in postSysctl {
            if let tStat = rawTruth[name] {
                aligned[name] = IfStat(
                    ibytes: align64ToPostSysctl(netstatVal: tStat.ibytes, postSysctlVal: sStat.ibytes),
                    obytes: align64ToPostSysctl(netstatVal: tStat.obytes, postSysctlVal: sStat.obytes)
                )
            } else {
                aligned[name] = sStat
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
        lastSampleDate = nowProvider()
        hasSampledOnce = false
        ticksSinceNetstatSync = 0

        let sameBoot = savedBootTime > 0 && abs(bootTime - savedBootTime) < 120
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

        let tol = Self.liveSyncToleranceBytes
        let clampedDt = min(max(dt, 0.5), 15.0)
        let maxHotplugBytes = max(UInt64(256 * 1024 * 1024), UInt64(clampedDt * 3_125_000_000.0))

        var dUp: UInt64 = 0
        var dDown: UInt64 = 0

        for (name, stat) in cur {
            if let t64 = truth64?[name] {
                let di: UInt64
                let dout: UInt64
                let nextCumIn: UInt64
                let nextCumOut: UInt64

                if let oldCum = cumulative64[name] {
                    if t64.ibytes >= oldCum.ibytes {
                        di = t64.ibytes - oldCum.ibytes
                        nextCumIn = t64.ibytes
                    } else if oldCum.ibytes - t64.ibytes <= tol {
                        di = 0
                        nextCumIn = oldCum.ibytes
                    } else {
                        // 物理网卡真实重置归零
                        di = t64.ibytes
                        nextCumIn = t64.ibytes
                    }

                    if t64.obytes >= oldCum.obytes {
                        dout = t64.obytes - oldCum.obytes
                        nextCumOut = t64.obytes
                    } else if oldCum.obytes - t64.obytes <= tol {
                        dout = 0
                        nextCumOut = oldCum.obytes
                    } else {
                        dout = t64.obytes
                        nextCumOut = t64.obytes
                    }
                } else {
                    di = (hasSampledOnce && t64.ibytes <= maxHotplugBytes) ? t64.ibytes : 0
                    dout = (hasSampledOnce && t64.obytes <= maxHotplugBytes) ? t64.obytes : 0
                    nextCumIn = t64.ibytes
                    nextCumOut = t64.obytes
                }

                dDown &+= di
                dUp &+= dout
                cumulative64[name] = IfStat(ibytes: nextCumIn, obytes: nextCumOut)
            } else if let prev = prevSysctl[name] {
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
            } else {
                let di = (hasSampledOnce && stat.ibytes <= maxHotplugBytes) ? stat.ibytes : 0
                let dout = (hasSampledOnce && stat.obytes <= maxHotplugBytes) ? stat.obytes : 0
                dDown &+= di
                dUp &+= dout
                cumulative64[name] = stat
            }
        }

        // 若 truth64 中包含 sysctl 当拍尚未列出的已统计物理接口，同样严格按差额守恒同步
        if let truth = truth64 {
            for (name, t64) in truth where cur[name] == nil {
                if let oldCum = cumulative64[name] {
                    let di: UInt64
                    let nextIn: UInt64
                    if t64.ibytes >= oldCum.ibytes {
                        di = t64.ibytes - oldCum.ibytes
                        nextIn = t64.ibytes
                    } else if oldCum.ibytes - t64.ibytes <= tol {
                        di = 0
                        nextIn = oldCum.ibytes
                    } else {
                        di = t64.ibytes
                        nextIn = t64.ibytes
                    }

                    let dout: UInt64
                    let nextOut: UInt64
                    if t64.obytes >= oldCum.obytes {
                        dout = t64.obytes - oldCum.obytes
                        nextOut = t64.obytes
                    } else if oldCum.obytes - t64.obytes <= tol {
                        dout = 0
                        nextOut = oldCum.obytes
                    } else {
                        dout = t64.obytes
                        nextOut = t64.obytes
                    }

                    dDown &+= di
                    dUp &+= dout
                    cumulative64[name] = IfStat(ibytes: nextIn, obytes: nextOut)
                } else {
                    cumulative64[name] = t64
                }
            }
        }

        prevSysctl = cur

        var upRate = 0.0
        var downRate = 0.0
        if hasSampledOnce && dt >= 0.15 && dt <= 15.0 {
            upRate = Double(dUp) / dt
            downRate = Double(dDown) / dt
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
            bootTime: bootTime
        )
    }

    /// 系统唤醒后立即同步 64 位网卡基线，并将唤醒期间的真实增量安全返回
    func reconcileAfterWake() -> InterfaceSampleResult {
        lastSampleDate = Date.distantPast
        return sample()
    }

    var ifLastDictionary: [String: [UInt64]] {
        cumulative64.mapValues { [$0.ibytes, $0.obytes] }
    }
}
