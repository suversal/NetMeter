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

        // 先统一非空 bundleId 到规范友好名称，确保同 BundleID 多进程与导出明细 100% 聚合一致
        var bundleToCanonicalName: [String: String] = [:]
        for r in rawProcs where !r.bundleId.isEmpty && !ProxyDetector.isProxyCore(r.process) {
            let bKey = r.bundleId.lowercased()
            if bundleToCanonicalName[bKey] == nil {
                bundleToCanonicalName[bKey] = r.displayName
            }
        }
        for a in proxyAttrs where !a.bundleId.isEmpty && a.appProcess != "__proxy_direct__" {
            let bKey = a.bundleId.lowercased()
            if bundleToCanonicalName[bKey] == nil {
                bundleToCanonicalName[bKey] = a.displayName
            }
        }

        for r in rawProcs {
            let isProxy = ProxyDetector.isProxyCore(r.process)
            let canonicalName = (!isProxy && !r.bundleId.isEmpty ? bundleToCanonicalName[r.bundleId.lowercased()] : nil) ?? r.displayName
            let key = isProxy ? "proxy::\(r.process)" : "app::\(canonicalName)"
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
                copy.displayName = canonicalName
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
        var remainingIdleUp: [String: UInt64] = [:]
        for p in proxyCores {
            coreCapUp[p.process, default: 0] &+= p.wanUp
            coreCapDown[p.process, default: 0] &+= p.wanDown
            remainingIdleUp[p.process] = min(p.idleWanUp, p.wanUp)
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

            // 若该归因记录对应的父代理进程在当前 rawProcs 中不存在或公网字节为 0（孤儿归因行），严格钳制为 0，绝不突破物理观测总量
            let capUp = coreCapUp[attr.proxyProcess] ?? 0
            let rawSumUp = rawAttrUpSumByProxy[attr.proxyProcess] ?? 0
            let alreadyUp = clientAttributedUpByProxy[attr.proxyProcess] ?? 0
            let remainCapUp = capUp > alreadyUp ? (capUp - alreadyUp) : 0
            let effUp: UInt64
            if capUp == 0 || remainCapUp == 0 {
                effUp = 0
            } else if rawSumUp > capUp && rawSumUp > 0 {
                effUp = min(remainCapUp, UInt64((Double(attr.estWanUp) * Double(capUp)) / Double(rawSumUp)))
            } else {
                effUp = min(remainCapUp, attr.estWanUp)
            }

            let capDown = coreCapDown[attr.proxyProcess] ?? 0
            let rawSumDown = rawAttrDownSumByProxy[attr.proxyProcess] ?? 0
            let alreadyDown = clientAttributedDownByProxy[attr.proxyProcess] ?? 0
            let remainCapDown = capDown > alreadyDown ? (capDown - alreadyDown) : 0
            let effDown: UInt64
            if capDown == 0 || remainCapDown == 0 {
                effDown = 0
            } else if rawSumDown > capDown && rawSumDown > 0 {
                effDown = min(remainCapDown, UInt64((Double(attr.estWanDown) * Double(capDown)) / Double(rawSumDown)))
            } else {
                effDown = min(remainCapDown, attr.estWanDown)
            }

            guard effUp > 0 || effDown > 0 else { continue }

            // 空闲上传是已计公网的一部分。客户端和代理残差既要守恒，
            // 又不能让任何一行的空闲量超过它实际分到的上传量。
            let idleLeft = remainingIdleUp[attr.proxyProcess] ?? 0
            let upAfter = remainCapUp - effUp
            let minimumIdle = idleLeft > upAfter ? idleLeft - upAfter : 0
            let effIdleUp = max(minimumIdle, min(effUp, idleLeft, attr.estIdleWanUp))
            remainingIdleUp[attr.proxyProcess] = idleLeft - effIdleUp
            clientAttributedUpByProxy[attr.proxyProcess, default: 0] &+= effUp
            clientAttributedDownByProxy[attr.proxyProcess, default: 0] &+= effDown

            let canonicalAttrName = (!attr.bundleId.isEmpty ? bundleToCanonicalName[attr.bundleId.lowercased()] : nil) ?? attr.displayName
            let rawAttrSum = Double(max(1, attr.estWanUp &+ attr.estWanDown))
            let effScale = min(1.0, Double(effUp &+ effDown) / rawAttrSum)
            let scaledSpark: [Double] = attr.trendSparkline.isEmpty
                ? []
                : attr.trendSparkline.map { $0 * effScale }

            if var existing = sharedAppsMap[canonicalAttrName] {
                existing.wanUp &+= effUp
                existing.wanDown &+= effDown
                existing.idleWanUp &+= effIdleUp
                existing.isProxiedEstimate = true
                if !existing.memberProcesses.contains(attr.appProcess) {
                    existing.memberProcesses.append(attr.appProcess)
                }
                if existing.bundleId.isEmpty && !attr.bundleId.isEmpty { existing.bundleId = attr.bundleId }
                if existing.path.isEmpty && !attr.path.isEmpty { existing.path = attr.path }
                if !scaledSpark.isEmpty {
                    if existing.trendSparkline.count == scaledSpark.count {
                        for i in 0..<scaledSpark.count {
                            existing.trendSparkline[i] += scaledSpark[i]
                        }
                    } else if existing.trendSparkline.isEmpty {
                        existing.trendSparkline = scaledSpark
                    }
                }
                sharedAppsMap[canonicalAttrName] = existing
            } else {
                let cat = AppCategoryCatalog.classify(
                    process: attr.appProcess,
                    displayName: canonicalAttrName,
                    bundleId: attr.bundleId,
                    overrides: overrides
                )
                sharedAppsMap[canonicalAttrName] = AppUsageRow(
                    process: attr.appProcess,
                    memberProcesses: [attr.appProcess],
                    displayName: canonicalAttrName,
                    bundleId: attr.bundleId,
                    path: attr.path,
                    category: cat,
                    wanUp: effUp,
                    wanDown: effDown,
                    lanUp: 0,
                    lanDown: 0,
                    idleWanUp: effIdleUp,
                    trendSparkline: scaledSpark,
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
                r.idleWanUp = remainingIdleUp[proc] ?? 0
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
