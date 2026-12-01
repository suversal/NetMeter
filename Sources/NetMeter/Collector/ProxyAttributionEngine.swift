import Foundation

/// 全局唯一标准代理流量归因合并引擎（确保 Popover、概览、应用页、时光机、A4 PDF 报告与 CSV/JSON 导出字节级 100% 守恒一致）
enum ProxyAttributionEngine {
    struct RankedAppsResult: Sendable {
        let byUpload: [AppUsageRow]
        let byDownload: [AppUsageRow]
        let allActive: [AppUsageRow]
    }

    static func merge(
        rawProcs: [AppUsageRow],
        proxyAttrs: [ProxyAttributionRow],
        overrides: [String: AppCategory]
    ) -> RankedAppsResult {
        var rawByKey: [String: AppUsageRow] = [:]
        rawByKey.reserveCapacity(rawProcs.count)

        for r in rawProcs {
            let isProxy = ProxyDetector.isProxyCore(r.process)
            let key = isProxy ? "proxy::\(r.process)" : "app::\(r.displayName)"
            if var cur = rawByKey[key] {
                cur.wanUp &+= r.wanUp
                cur.wanDown &+= r.wanDown
                cur.lanUp &+= r.lanUp
                cur.lanDown &+= r.lanDown
                cur.idleWanUp &+= r.idleWanUp
                for mp in r.memberProcesses where !cur.memberProcesses.contains(mp) {
                    cur.memberProcesses.append(mp)
                }
                if !cur.memberProcesses.contains(r.process) {
                    cur.memberProcesses.append(r.process)
                }
                if cur.bundleId.isEmpty && !r.bundleId.isEmpty { cur.bundleId = r.bundleId }
                if cur.path.isEmpty && !r.path.isEmpty { cur.path = r.path }
                if cur.trendSparkline.count == r.trendSparkline.count {
                    for i in 0..<cur.trendSparkline.count {
                        cur.trendSparkline[i] += r.trendSparkline[i]
                    }
                } else if cur.trendSparkline.isEmpty {
                    cur.trendSparkline = r.trendSparkline
                }
                rawByKey[key] = cur
            } else {
                var copy = r
                if copy.memberProcesses.isEmpty {
                    copy.memberProcesses = [r.process]
                }
                copy.category = AppCategoryCatalog.classify(
                    process: copy.process,
                    displayName: copy.displayName,
                    bundleId: copy.bundleId,
                    overrides: overrides
                )
                rawByKey[key] = copy
            }
        }

        var sharedAppsMap: [String: AppUsageRow] = [:]
        sharedAppsMap.reserveCapacity(rawByKey.count)
        var proxyCores: [AppUsageRow] = []

        for (_, row) in rawByKey {
            if ProxyDetector.isProxyCore(row.process) {
                proxyCores.append(row)
            } else {
                sharedAppsMap[row.displayName] = row
            }
        }

        // 先统计各代理内核实际采集到的物理公网总量上限，防止极端情况下估算和超过内核物理公网字节
        var coreCapUp: [String: UInt64] = [:]
        var coreCapDown: [String: UInt64] = [:]
        for p in proxyCores {
            coreCapUp[p.process, default: 0] &+= p.wanUp
            coreCapDown[p.process, default: 0] &+= p.wanDown
        }

        var rawAttrUpSumByProxy: [String: UInt64] = [:]
        var rawAttrDownSumByProxy: [String: UInt64] = [:]
        for attr in proxyAttrs where attr.appProcess != "__proxy_direct__" {
            rawAttrUpSumByProxy[attr.proxyProcess, default: 0] &+= attr.estWanUp
            rawAttrDownSumByProxy[attr.proxyProcess, default: 0] &+= attr.estWanDown
        }

        var clientAttributedUpByProxy: [String: UInt64] = [:]
        var clientAttributedDownByProxy: [String: UInt64] = [:]

        for attr in proxyAttrs {
            if attr.appProcess == "__proxy_direct__" {
                // __proxy_direct__ 为代理自身规则更新/延迟探测流量，保留在代理残差（代理自身）中，绝不扣除丢弃
                continue
            }
            guard attr.estWanUp > 0 || attr.estWanDown > 0 else { continue }

            let capUp = coreCapUp[attr.proxyProcess]
            let rawSumUp = rawAttrUpSumByProxy[attr.proxyProcess] ?? 0
            let effUp: UInt64
            if let capUp, rawSumUp > capUp && rawSumUp > 0 {
                effUp = UInt64((Double(attr.estWanUp) * Double(capUp)) / Double(rawSumUp))
            } else {
                effUp = attr.estWanUp
            }

            let capDown = coreCapDown[attr.proxyProcess]
            let rawSumDown = rawAttrDownSumByProxy[attr.proxyProcess] ?? 0
            let effDown: UInt64
            if let capDown, rawSumDown > capDown && rawSumDown > 0 {
                effDown = UInt64((Double(attr.estWanDown) * Double(capDown)) / Double(rawSumDown))
            } else {
                effDown = attr.estWanDown
            }

            let effIdleUp = min(effUp, attr.estIdleWanUp)
            guard effUp > 0 || effDown > 0 else { continue }

            clientAttributedUpByProxy[attr.proxyProcess, default: 0] &+= effUp
            clientAttributedDownByProxy[attr.proxyProcess, default: 0] &+= effDown

            if var existing = sharedAppsMap[attr.displayName] {
                existing.wanUp &+= effUp
                existing.wanDown &+= effDown
                existing.idleWanUp &+= effIdleUp
                existing.isProxiedEstimate = true
                if !existing.memberProcesses.contains(attr.appProcess) {
                    existing.memberProcesses.append(attr.appProcess)
                }
                if existing.bundleId.isEmpty && !attr.bundleId.isEmpty { existing.bundleId = attr.bundleId }
                if existing.path.isEmpty && !attr.path.isEmpty { existing.path = attr.path }
                sharedAppsMap[attr.displayName] = existing
            } else {
                let cat = AppCategoryCatalog.classify(
                    process: attr.appProcess,
                    displayName: attr.displayName,
                    bundleId: attr.bundleId,
                    overrides: overrides
                )
                sharedAppsMap[attr.displayName] = AppUsageRow(
                    process: attr.appProcess,
                    memberProcesses: [attr.appProcess],
                    displayName: attr.displayName,
                    bundleId: attr.bundleId,
                    path: attr.path,
                    category: cat,
                    wanUp: effUp,
                    wanDown: effDown,
                    lanUp: 0,
                    lanDown: 0,
                    idleWanUp: effIdleUp,
                    isProxiedEstimate: true
                )
            }
        }

        for proxyRow in proxyCores {
            let proc = proxyRow.process
            let realClientUp = clientAttributedUpByProxy[proc] ?? 0
            let realClientDown = clientAttributedDownByProxy[proc] ?? 0
            let residualUp = proxyRow.wanUp > realClientUp ? (proxyRow.wanUp - realClientUp) : 0
            let residualDown = proxyRow.wanDown > realClientDown ? (proxyRow.wanDown - realClientDown) : 0

            if residualUp > 0 || residualDown > 0 || proxyRow.lanUp > 0 || proxyRow.lanDown > 0 {
                var r = proxyRow
                r.wanUp = residualUp
                r.wanDown = residualDown
                r.idleWanUp = min(r.idleWanUp, residualUp)
                if realClientUp > 0 || realClientDown > 0 {
                    r.displayName = "\(proxyRow.displayName)（代理自身）"
                }
                sharedAppsMap["proxy_self::\(proc)"] = r
            }
        }

        let allActive = sharedAppsMap.values
            .filter { $0.wanUp > 0 || $0.wanDown > 0 || $0.lanUp > 0 || $0.lanDown > 0 }
            .sorted { a, b in
                if a.wanUp != b.wanUp { return a.wanUp > b.wanUp }
                return a.wanDown > b.wanDown
            }

        let uploadList = allActive
            .filter { $0.wanUp > 0 }
            .sorted { a, b in
                if a.wanUp != b.wanUp { return a.wanUp > b.wanUp }
                return a.wanDown > b.wanDown
            }

        let downloadList = allActive
            .filter { $0.wanDown > 0 }
            .sorted { a, b in
                if a.wanDown != b.wanDown { return a.wanDown > b.wanDown }
                return a.wanUp > b.wanUp
            }

        return RankedAppsResult(byUpload: uploadList, byDownload: downloadList, allActive: allActive)
    }
}
