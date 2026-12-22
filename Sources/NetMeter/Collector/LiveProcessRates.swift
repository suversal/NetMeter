import Foundation

extension LiveProcessRateItem {
    var applicationKey: String {
        bundleId.isEmpty ? "process:\(process)" : "bundle:\(bundleId.lowercased())"
    }
}

/// 一帧只归因一次。菜单按显示名汇总，提醒按应用身份判断公网速率，不受菜单行数限制。
struct LiveProcessRates: Sendable {
    static let empty = LiveProcessRates(connections: [], proxied: [], wanUp: 0, wanDown: 0)
    let ranked: [LiveProcessRateItem]
    let heavyTransfers: [LiveProcessRateItem]

    init(connections: [ActiveConnection], proxied: [LiveProcessRateItem], wanUp: Double, wanDown: Double) {
        typealias Rates = [String: LiveProcessRateItem]
        func add(_ item: LiveProcessRateItem, to rates: inout Rates, key: String) {
            guard let existing = rates[key] else {
                rates[key] = item
                return
            }
            var sum = existing.bundleId.isEmpty && !item.bundleId.isEmpty ? item : existing
            sum.upRate = existing.upRate + item.upRate
            sum.downRate = existing.downRate + item.downRate
            sum.isProxied = existing.isProxied || item.isProxied
            rates[key] = sum
        }
        func rankedBefore(_ a: LiveProcessRateItem, _ b: LiveProcessRateItem) -> Bool {
            if a.totalRate != b.totalRate { return a.totalRate > b.totalRate }
            if a.displayName != b.displayName { return a.displayName < b.displayName }
            return a.process < b.process
        }

        var byApplication: Rates = [:]
        var resolvedKeys: [String: String] = [:]
        func addWAN(_ item: LiveProcessRateItem) {
            let key = item.applicationKey
            if !item.bundleId.isEmpty {
                // 同名可执行文件可能属于不同应用，遇到歧义时不猜测缺少 bundle ID 的连接。
                if let existing = resolvedKeys[item.process], existing != key {
                    resolvedKeys[item.process] = ""
                } else {
                    resolvedKeys[item.process] = key
                }
            }
            add(item, to: &byApplication, key: key)
        }
        var byDisplay: Rates = [:]
        var cores: Rates = [:]
        var clients: Rates = [:]
        for item in proxied where item.totalRate > 0 {
            add(item, to: &clients, key: item.process)
        }
        let attributed = Set(clients.keys)
        var directUp = 0.0, directDown = 0.0
        for conn in connections {
            let core = ProxyDetector.isProxyCore(conn.process)
            guard core || conn.upRate > 0.5 || conn.downRate > 0.5 else { continue }
            let item = LiveProcessRateItem(
                process: conn.process, displayName: conn.displayName, bundleId: conn.bundleId, path: conn.path,
                upRate: conn.upRate, downRate: conn.downRate, isProxied: conn.viaProxy
            )
            if conn.viaProxy {
                // 同一个客户端可同时出现在连接表和代理归因中，仅在没有归因时用连接补齐。
                if !core && !attributed.contains(conn.process) { add(item, to: &clients, key: conn.process) }
            } else if core {
                if !conn.isLAN { add(item, to: &cores, key: conn.process) }
            } else if conn.isLAN {
                add(item, to: &byDisplay, key: item.displayName)
            } else {
                directUp += item.upRate
                directDown += item.downRate
                addWAN(item)
            }
        }

        // 有物理出口时逐方向按出口分摊。缺少出口记录时只分配直连以外的公网余量。
        func budget(physical: Double, total: Double, direct: Double) -> Double {
            let remaining = max(0, total - direct)
            if cores.isEmpty { return remaining }
            return min(physical, remaining)
        }
        let physicalUp = cores.values.reduce(0) { $0 + $1.upRate }
        let physicalDown = cores.values.reduce(0) { $0 + $1.downRate }
        let capUp = budget(physical: physicalUp, total: wanUp, direct: directUp)
        let capDown = budget(physical: physicalDown, total: wanDown, direct: directDown)
        let estUp = clients.values.reduce(0) { $0 + $1.upRate }
        let estDown = clients.values.reduce(0) { $0 + $1.downRate }
        let upScale = estUp > capUp ? capUp / estUp : 1
        let downScale = estDown > capDown ? capDown / estDown : 1
        var emittedProxied = false
        for var item in clients.values {
            item.upRate *= upScale
            item.downRate *= downScale
            item.isProxied = true
            guard item.totalRate > 0.5 else { continue }
            emittedProxied = true
            addWAN(item)
        }
        for (process, key) in resolvedKeys where !key.isEmpty {
            if let unresolved = byApplication.removeValue(forKey: "process:\(process)") {
                add(unresolved, to: &byApplication, key: key)
            }
        }
        heavyTransfers = byApplication.values.filter {
            $0.process != "NetMeter" && !ProxyDetector.isProxyCore($0.process)
                && ($0.upRate >= 1_000_000 || $0.downRate >= 5_000_000)
        }.sorted(by: rankedBefore)

        for item in byApplication.values {
            add(item, to: &byDisplay, key: item.displayName)
        }
        for var core in cores.values {
            core.upRate *= physicalUp > 0 ? max(0, capUp - estUp) / physicalUp : 0
            core.downRate *= physicalDown > 0 ? max(0, capDown - estDown) / physicalDown : 0
            guard core.totalRate > 0.5 else { continue }
            if emittedProxied {
                core = LiveProcessRateItem(
                    process: core.process, displayName: "\(core.displayName)（代理自身）",
                    bundleId: core.bundleId, path: core.path, upRate: core.upRate, downRate: core.downRate,
                    isProxied: false
                )
            }
            add(core, to: &byDisplay, key: core.displayName)
        }
        ranked = byDisplay.values.sorted(by: rankedBefore)
    }
}
