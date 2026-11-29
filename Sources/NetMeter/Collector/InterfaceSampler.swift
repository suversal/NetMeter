import Foundation

struct InterfaceSampleResult: Sendable {
    let now: Date
    let deltaUp: UInt64
    let deltaDown: UInt64
    let totalUpRate: Double
    let totalDownRate: Double
    let cumulative64: [String: IfStat]
    let bootTime: Int
}

/// 物理网卡采样器（在 Collector 后台串行队列上运行）
final class InterfaceSampler: @unchecked Sendable {
    private var prevSysctl: [String: IfStat] = [:]
    private(set) var cumulative64: [String: IfStat] = [:]
    private(set) var bootTime: Int = Counters.bootTime()
    private var lastSampleDate: Date = Date()
    private var hasSampledOnce = false
    private var ticksSinceNetstatSync = 0

    /// 初始化基线：同一次开机重启补齐漏掉的网卡总量；对各网卡各方向允许小幅取整容差并钳制负数，避免误判为新开机丢失缺口（修复 Defect #2）
    func initializeBaseline(savedBootTime: Int, savedIfLast: [String: [UInt64]]) -> (gapUp: UInt64, gapDown: UInt64) {
        bootTime = Counters.bootTime()
        prevSysctl = Counters.countedInterfaces()
        var truth = Counters.netstat().filter { Counters.isCounted($0.key) }
        if truth.isEmpty {
            truth = prevSysctl
        }
        cumulative64 = truth
        lastSampleDate = Date()
        hasSampledOnce = false

        let sameBoot = savedBootTime > 0 && abs(bootTime - savedBootTime) < 120
        var gapUp: UInt64 = 0
        var gapDown: UInt64 = 0

        if sameBoot && !savedIfLast.isEmpty {
            for (name, cur) in truth {
                guard let vals = savedIfLast[name], vals.count == 2 else { continue }
                let savedIn = vals[0]
                let savedOut = vals[1]

                // 允许 ≤ 2MB 或 0.5% 的取整/同步偏差：若 cur 略低于 saved，钳制增量为 0 并保留单调高水位；
                // 若远低于 saved（如外置网卡热插拔重置），仅跳过该重置方向，绝不丢弃其他方向或整机缺口
                let tolIn = max(UInt64(2 * 1024 * 1024), savedIn / 200)
                if cur.ibytes >= savedIn {
                    gapDown &+= (cur.ibytes - savedIn)
                } else if savedIn - cur.ibytes <= tolIn {
                    cumulative64[name]?.ibytes = savedIn
                }

                let tolOut = max(UInt64(2 * 1024 * 1024), savedOut / 200)
                if cur.obytes >= savedOut {
                    gapUp &+= (cur.obytes - savedOut)
                } else if savedOut - cur.obytes <= tolOut {
                    cumulative64[name]?.obytes = savedOut
                }
            }
        }
        return (gapUp, gapDown)
    }

    func sample() -> InterfaceSampleResult {
        let now = Date()
        bootTime = Counters.bootTime()
        let cur = Counters.countedInterfaces()

        var dUp: UInt64 = 0
        var dDown: UInt64 = 0
        for (name, stat) in cur {
            let prev = prevSysctl[name] ?? stat
            let di = Counters.delta(stat.ibytes, prev.ibytes)
            let dout = Counters.delta(stat.obytes, prev.obytes)
            dDown &+= di
            dUp &+= dout
            let oldCum = cumulative64[name] ?? IfStat(ibytes: 0, obytes: 0)
            cumulative64[name] = IfStat(ibytes: oldCum.ibytes &+ di, obytes: oldCum.obytes &+ dout)
        }
        prevSysctl = cur

        // 每 60 次采样（约 2 分钟）与 netstat 64 位计数单调对齐（取 max 防止出现微小回退）
        ticksSinceNetstatSync += 1
        if ticksSinceNetstatSync >= 60 {
            ticksSinceNetstatSync = 0
            let truth = Counters.netstat().filter { Counters.isCounted($0.key) }
            for (name, t) in truth {
                let old = cumulative64[name] ?? IfStat(ibytes: 0, obytes: 0)
                let tolIn = max(UInt64(64 * 1024), old.ibytes / 1000)
                let tolOut = max(UInt64(64 * 1024), old.obytes / 1000)
                let nextIn = (t.ibytes < old.ibytes && old.ibytes - t.ibytes <= tolIn) ? old.ibytes : t.ibytes
                let nextOut = (t.obytes < old.obytes && old.obytes - t.obytes <= tolOut) ? old.obytes : t.obytes
                cumulative64[name] = IfStat(ibytes: nextIn, obytes: nextOut)
            }
        }

        let dt = now.timeIntervalSince(lastSampleDate)
        var upRate = 0.0
        var downRate = 0.0
        if hasSampledOnce && dt >= 0.15 {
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

    var ifLastDictionary: [String: [UInt64]] {
        cumulative64.mapValues { [$0.ibytes, $0.obytes] }
    }
}
