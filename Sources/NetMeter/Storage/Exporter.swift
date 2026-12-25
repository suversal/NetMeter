import AppKit
import Foundation

enum ExportFormat: Sendable {
    case dailySummaryCSV
    case appDailyDetailCSV
    case fullJSON
}

enum ExportSaveOutcome: Sendable {
    case cancelled
    case saved(URL)
    case failed(String)
}

enum TrafficExporter {
    /// UTF-8 BOM，确保 macOS 上的 Microsoft Excel 与 Apple Numbers 直接打开中文列名不乱码
    private static let utf8BOM = "\u{FEFF}"

    static func generateDailySummaryCSV(
        db: Database,
        locationFilter: LocationFilterSelection = .ispCountedOnly
    ) -> String {
        let allHours = db.queryAllTotalsHoursForExport(locationFilter: locationFilter)
        var dayMap: [String: TrafficBucket] = [:]
        for (hTs, b) in allHours {
            let k = Fmt.dayKeyFormatter.string(from: Date(timeIntervalSince1970: TimeInterval(hTs)))
            dayMap[k, default: TrafficBucket()].add(b)
        }

        var lines: [String] = []
        lines.append([
            "日期",
            "公网上传(GB)", "公网下载(GB)", "空闲公网上传(GB)",
            "局域网上传(GB)", "局域网下载(GB)",
            "未归类上传(GB)", "未归类下载(GB)",
            "网卡总上传(GB)", "网卡总下载(GB)",
            "公网上传(字节)", "公网下载(字节)", "空闲公网上传(字节)",
            "局域网上传(字节)", "局域网下载(字节)",
            "未归类上传(字节)", "未归类下载(字节)",
            "网卡总上传(字节)", "网卡总下载(字节)"
        ].joined(separator: ","))

        for dayKey in dayMap.keys.sorted() {
            let b = dayMap[dayKey] ?? TrafficBucket()
            let row: [String] = [
                dayKey,
                Fmt.gbString(b.wanUp, digits: 4),
                Fmt.gbString(b.wanDown, digits: 4),
                Fmt.gbString(b.idleWanUp, digits: 4),
                Fmt.gbString(b.lanUp, digits: 4),
                Fmt.gbString(b.lanDown, digits: 4),
                Fmt.gbString(b.unclassifiedUp, digits: 4),
                Fmt.gbString(b.unclassifiedDown, digits: 4),
                Fmt.gbString(b.totalUp, digits: 4),
                Fmt.gbString(b.totalDown, digits: 4),
                String(b.wanUp),
                String(b.wanDown),
                String(b.idleWanUp),
                String(b.lanUp),
                String(b.lanDown),
                String(b.unclassifiedUp),
                String(b.unclassifiedDown),
                String(b.totalUp),
                String(b.totalDown)
            ]
            lines.append(row.joined(separator: ","))
        }
        return utf8BOM + lines.joined(separator: "\r\n") + "\r\n"
    }

    private static func scopeLabel(for filter: LocationFilterSelection, locations: [NetworkLocationRecord]) -> String {
        switch filter {
        case .ispCountedOnly:
            return "仅固定宽带（已排除热点与停机补算）"
        case .hotspotOnly:
            return "仅手机热点"
        case .allLocations:
            return "全部网络合计"
        case .single(let locId):
            return locations.first(where: { $0.locationId == locId })?.canonicalDisplayName ?? locId
        }
    }

    private static func mergedDailyAppUsage(
        db: Database,
        locationFilter: LocationFilterSelection,
        overrides: [String: AppCategory]
    ) -> [(day: String, row: AppUsageRow)] {
        let allUsage = db.queryAllUsageHoursForExport(locationFilter: locationFilter)
        let allAttrs = db.queryAllProxyAttributionHoursForExport(locationFilter: locationFilter)

        // 先在全量导出区间内按非空 bundleId 统一规范友好应用名，确保与 queryAppUsageRaw 聚合口径 100% 一致
        var bundleToCanonicalName: [String: String] = [:]
        for (_, r) in allUsage where !r.bundleId.isEmpty && !ProxyDetector.isProxyCore(r.process) {
            let bKey = r.bundleId.lowercased()
            if bundleToCanonicalName[bKey] == nil {
                bundleToCanonicalName[bKey] = r.displayName
            }
        }
        for (_, a) in allAttrs where !a.bundleId.isEmpty && a.appProcess != "__proxy_direct__" {
            let bKey = a.bundleId.lowercased()
            if bundleToCanonicalName[bKey] == nil {
                bundleToCanonicalName[bKey] = a.displayName
            }
        }

        var rawByDay: [String: [AppUsageRow]] = [:]
        var attrsByDay: [String: [ProxyAttributionRow]] = [:]
        var allDays = Set<String>()

        for (hTs, var r) in allUsage {
            if !ProxyDetector.isProxyCore(r.process), !r.bundleId.isEmpty,
               let canonical = bundleToCanonicalName[r.bundleId.lowercased()] {
                r.displayName = canonical
            }
            let dKey = Fmt.dayKeyFormatter.string(from: Date(timeIntervalSince1970: TimeInterval(hTs)))
            allDays.insert(dKey)
            rawByDay[dKey, default: []].append(r)
        }
        for (hTs, var a) in allAttrs {
            if a.appProcess != "__proxy_direct__", !a.bundleId.isEmpty,
               let canonical = bundleToCanonicalName[a.bundleId.lowercased()] {
                a.displayName = canonical
            }
            let dKey = Fmt.dayKeyFormatter.string(from: Date(timeIntervalSince1970: TimeInterval(hTs)))
            allDays.insert(dKey)
            attrsByDay[dKey, default: []].append(a)
        }

        var output: [(day: String, row: AppUsageRow)] = []
        for dayKey in allDays.sorted() {
            let merged = ProxyAttributionEngine.merge(
                rawProcs: rawByDay[dayKey] ?? [],
                proxyAttrs: attrsByDay[dayKey] ?? [],
                overrides: overrides
            ).allActive
            for r in merged {
                output.append((dayKey, r))
            }
        }
        return output
    }

    static func generateAppDailyDetailCSV(
        db: Database,
        locationFilter: LocationFilterSelection = .ispCountedOnly,
        overrides: [String: AppCategory] = [:]
    ) -> String {
        let mergedRows = db.withReadSnapshot {
            mergedDailyAppUsage(db: db, locationFilter: locationFilter, overrides: overrides)
        } ?? mergedDailyAppUsage(db: db, locationFilter: locationFilter, overrides: overrides)

        var lines: [String] = []
        lines.append([
            "日期", "应用名称", "分类", "传输通道", "进程名", "BundleID",
            "公网上传(GB)", "公网下载(GB)", "空闲公网上传(GB)",
            "局域网上传(GB)", "局域网下载(GB)",
            "公网上传(字节)", "公网下载(字节)", "空闲公网上传(字节)",
            "局域网上传(字节)", "局域网下载(字节)"
        ].joined(separator: ","))

        for item in mergedRows {
            let r = item.row
            let fields: [String] = [
                item.day,
                escapeCSV(r.displayName),
                escapeCSV(r.category.rawValue),
                escapeCSV(r.isProxiedEstimate ? "经代理估算" : "物理直连"),
                escapeCSV(r.process),
                escapeCSV(r.bundleId),
                Fmt.gbString(r.wanUp, digits: 4),
                Fmt.gbString(r.wanDown, digits: 4),
                Fmt.gbString(r.idleWanUp, digits: 4),
                Fmt.gbString(r.lanUp, digits: 4),
                Fmt.gbString(r.lanDown, digits: 4),
                String(r.wanUp),
                String(r.wanDown),
                String(r.idleWanUp),
                String(r.lanUp),
                String(r.lanDown)
            ]
            lines.append(fields.joined(separator: ","))
        }
        return utf8BOM + lines.joined(separator: "\r\n") + "\r\n"
    }

    static func generateFullJSON(
        db: Database,
        locationFilter: LocationFilterSelection = .ispCountedOnly,
        overrides: [String: AppCategory] = [:],
        includeAllLocations: Bool = false,
        maskSensitiveInfo: Bool = false
    ) -> Data? {
        struct DailyRecord: Codable {
            let date: String
            let wanUploadBytes: UInt64
            let wanDownloadBytes: UInt64
            let idleWanUploadBytes: UInt64
            let lanUploadBytes: UInt64
            let lanDownloadBytes: UInt64
            let unclassifiedUploadBytes: UInt64
            let unclassifiedDownloadBytes: UInt64
            let totalUploadBytes: UInt64
            let totalDownloadBytes: UInt64
        }

        struct AppDailyRecord: Codable {
            let date: String
            let displayName: String
            let category: String
            let isProxiedEstimate: Bool
            let process: String
            let bundleId: String
            let wanUploadBytes: UInt64
            let wanDownloadBytes: UInt64
            let idleWanUploadBytes: UInt64
            let lanUploadBytes: UInt64
            let lanDownloadBytes: UInt64
        }

        struct LocationBreakdownRecord: Codable {
            let locationId: String
            let name: String
            let ssid: String
            let interfaceName: String
            let includeInISP: Bool
            let wanUploadBytes: UInt64
            let wanDownloadBytes: UInt64
            let idleWanUploadBytes: UInt64
            let lanUploadBytes: UInt64
            let lanDownloadBytes: UInt64
            let unclassifiedUploadBytes: UInt64
            let unclassifiedDownloadBytes: UInt64
            let totalUploadBytes: UInt64
            let totalDownloadBytes: UInt64
            let dailySummary: [DailyRecord]
        }

        struct ExportPayload: Codable {
            let app: String
            let version: String
            let exportedAt: Date
            let locationFilter: String
            let exportScope: String
            let privacyMasked: Bool
            let locationScopeDescription: String
            let unitStandard: String
            let accountingNote: String
            let dailySummary: [DailyRecord]
            let appDailyBreakdown: [AppDailyRecord]
            let allLocationsDailySummary: [DailyRecord]
            let allLocationsAppDailyBreakdown: [AppDailyRecord]
            let locations: [LocationBreakdownRecord]
        }

        func makeDailyRecords(from hours: [(hourTs: Int, bucket: TrafficBucket)]) -> [DailyRecord] {
            var dayMap: [String: TrafficBucket] = [:]
            for (hTs, b) in hours {
                let k = Fmt.dayKeyFormatter.string(from: Date(timeIntervalSince1970: TimeInterval(hTs)))
                dayMap[k, default: TrafficBucket()].add(b)
            }
            return dayMap.keys.sorted().map { k -> DailyRecord in
                let b = dayMap[k] ?? TrafficBucket()
                return DailyRecord(
                    date: k,
                    wanUploadBytes: b.wanUp,
                    wanDownloadBytes: b.wanDown,
                    idleWanUploadBytes: b.idleWanUp,
                    lanUploadBytes: b.lanUp,
                    lanDownloadBytes: b.lanDown,
                    unclassifiedUploadBytes: b.unclassifiedUp,
                    unclassifiedDownloadBytes: b.unclassifiedDown,
                    totalUploadBytes: b.totalUp,
                    totalDownloadBytes: b.totalDown
                )
            }
        }

        func makeAppRecords(from mergedApps: [(day: String, row: AppUsageRow)]) -> [AppDailyRecord] {
            mergedApps.map { item -> AppDailyRecord in
                let r = item.row
                return AppDailyRecord(
                    date: item.day,
                    displayName: r.displayName,
                    category: r.category.rawValue,
                    isProxiedEstimate: r.isProxiedEstimate,
                    process: r.process,
                    bundleId: r.bundleId,
                    wanUploadBytes: r.wanUp,
                    wanDownloadBytes: r.wanDown,
                    idleWanUploadBytes: r.idleWanUp,
                    lanUploadBytes: r.lanUp,
                    lanDownloadBytes: r.lanDown
                )
            }
        }

        let exportFullArchive = includeAllLocations || locationFilter == .allLocations
        let detailScope: LocationFilterSelection = exportFullArchive ? .allLocations : locationFilter
        guard let input = db.withReadSnapshot({
            let locations = db.fetchAllLocationsForExport(locationFilter: detailScope)
            let byLocation = db.queryAllTotalsByLocationAndHourForExport(locationFilter: detailScope)
            let detailHours = byLocation.map { (hourTs: $0.hourTs, bucket: $0.bucket) }
            let summaryHours = locationFilter == detailScope
                ? detailHours : db.queryAllTotalsHoursForExport(locationFilter: locationFilter)
            let apps = mergedDailyAppUsage(db: db, locationFilter: locationFilter, overrides: overrides)
            let detailApps = locationFilter == detailScope
                ? apps : mergedDailyAppUsage(db: db, locationFilter: detailScope, overrides: overrides)
            return (locations: locations, byLocation: byLocation, summaryHours: summaryHours,
                    detailHours: detailHours, apps: apps, detailApps: detailApps)
        }) else { return nil }

        let knownLocations = input.locations
        let dailySummary = makeDailyRecords(from: input.summaryHours)
        let appBreakdown = makeAppRecords(from: input.apps)
        let allLocationsDaily = locationFilter == detailScope ? dailySummary : makeDailyRecords(from: input.detailHours)
        let allLocationsApps = locationFilter == detailScope ? appBreakdown : makeAppRecords(from: input.detailApps)
        let rawByLocAndHour = input.byLocation
        var hoursByLocId: [String: [(hourTs: Int, bucket: TrafficBucket)]] = [:]
        var totalsByLocId: [String: TrafficBucket] = [:]
        for (locId, hTs, b) in rawByLocAndHour {
            hoursByLocId[locId, default: []].append((hTs, b))
            totalsByLocId[locId, default: TrafficBucket()].add(b)
        }

        var locMetaMap: [String: NetworkLocationRecord] = [:]
        for loc in knownLocations {
            locMetaMap[loc.locationId] = loc
        }

        // 两类数据已由数据库的同一位置谓词筛选，包括同名位置和内部补算桶。
        let scopedLocIds = Set(locMetaMap.keys).union(totalsByLocId.keys).sorted()

        let locationRecords: [LocationBreakdownRecord] = scopedLocIds.map { locId in
            let meta = locMetaMap[locId]
            let tot = totalsByLocId[locId] ?? TrafficBucket()
            let locDaily = makeDailyRecords(from: hoursByLocId[locId] ?? [])
            let rawSSID = meta?.ssid ?? ""
            let outSSID = Fmt.maskSSID(rawSSID, masked: maskSensitiveInfo, preservePlaceholders: false)
            let outLocId = meta?.exportField(locId, masked: maskSensitiveInfo) ?? Fmt.maskIP(locId, masked: maskSensitiveInfo)
            let outName = meta?.exportDisplayName(masked: maskSensitiveInfo) ?? outLocId
            return LocationBreakdownRecord(
                locationId: outLocId,
                name: outName,
                ssid: outSSID,
                interfaceName: meta?.interfaceName ?? "",
                includeInISP: meta?.includeInISP ?? false,
                wanUploadBytes: tot.wanUp,
                wanDownloadBytes: tot.wanDown,
                idleWanUploadBytes: tot.idleWanUp,
                lanUploadBytes: tot.lanUp,
                lanDownloadBytes: tot.lanDown,
                unclassifiedUploadBytes: tot.unclassifiedUp,
                unclassifiedDownloadBytes: tot.unclassifiedDown,
                totalUploadBytes: tot.totalUp,
                totalDownloadBytes: tot.totalDown,
                dailySummary: locDaily
            )
        }

        let rawScopeDesc = scopeLabel(for: locationFilter, locations: knownLocations)
        let lookupKey = locationFilter.storageKey
        let outFilter = locMetaMap[lookupKey]?.exportField(lookupKey, masked: maskSensitiveInfo)
            ?? Fmt.maskIP(lookupKey, masked: maskSensitiveInfo)
        let outScopeDesc: String
        switch locationFilter {
        case .single:
            outScopeDesc = locMetaMap[lookupKey]?.exportDisplayName(masked: maskSensitiveInfo, canonical: true)
                ?? Fmt.maskIP(lookupKey, masked: maskSensitiveInfo)
        case .allLocations, .ispCountedOnly, .hotspotOnly:
            outScopeDesc = rawScopeDesc
        }

        let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "3.5.0"
        let payload = ExportPayload(
            app: "NetMeter",
            version: appVersion,
            exportedAt: Date(),
            locationFilter: outFilter,
            exportScope: exportFullArchive ? "all_locations_archive" : "filtered_scope_only",
            privacyMasked: maskSensitiveInfo,
            locationScopeDescription: outScopeDesc,
            unitStandard: "十进制 (1 GB = 1,000,000,000 Bytes)",
            accountingNote: exportFullArchive
                ? "公网 = 可追溯公网连接增量之和（经本地代理流量已按每小时每位置父核物理上限核验合入真实客户端且守恒不重计）；局域网 = 私网/链路本地/自定义CIDR连接增量之和；未归类 = 物理网卡总计 - 公网 - 局域网。本次导出已按用户选择包含全部网络位置归档明细。"
                : "公网 = 可追溯公网连接增量之和（经本地代理流量已按每小时每位置父核物理上限核验合入真实客户端且守恒不重计）；局域网 = 私网/链路本地/自定义CIDR连接增量之和；未归类 = 物理网卡总计 - 公网 - 局域网。本次导出严格限定于当前所选网络范围，不含其他网络位置。",
            dailySummary: dailySummary,
            appDailyBreakdown: appBreakdown,
            allLocationsDailySummary: allLocationsDaily,
            allLocationsAppDailyBreakdown: allLocationsApps,
            locations: locationRecords
        )

        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try? enc.encode(payload)
    }

    @MainActor
    static func saveWithPanelAsync(
        format: ExportFormat,
        appState: AppState,
        completion: @escaping @MainActor @Sendable (ExportSaveOutcome) -> Void
    ) {
        let tsFmt = DateFormatter()
        tsFmt.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = tsFmt.string(from: Date())

        let panel = NSSavePanel()
        panel.canCreateDirectories = true

        var includeAllCheck: NSButton? = nil
        var maskPrivacyCheck: NSButton? = nil

        switch format {
        case .dailySummaryCSV:
            panel.title = "导出按日汇总 CSV"
            panel.nameFieldStringValue = "NetMeter-按日汇总-\(stamp).csv"
        case .appDailyDetailCSV:
            panel.title = "导出按应用按日明细 CSV"
            panel.nameFieldStringValue = "NetMeter-应用明细-\(stamp).csv"
        case .fullJSON:
            panel.title = "导出 JSON 流量数据"
            panel.nameFieldStringValue = "NetMeter-流量导出-\(stamp).json"
            let accessory = NSView(frame: NSRect(x: 0, y: 0, width: 420, height: 54))
            let scopeBtn = NSButton(
                checkboxWithTitle: "包含其他网络位置的全量归档备份（不勾选则仅导出当前所选网络范围）",
                target: nil,
                action: nil
            )
            scopeBtn.frame = NSRect(x: 12, y: 28, width: 396, height: 20)
            scopeBtn.state = (appState.locationFilter == .allLocations) ? .on : .off

            let maskBtn = NSButton(
                checkboxWithTitle: "对 Wi‑Fi 名称 (SSID)、网关 MAC 与敏感地址执行隐私脱敏",
                target: nil,
                action: nil
            )
            maskBtn.frame = NSRect(x: 12, y: 4, width: 396, height: 20)
            maskBtn.state = appState.settings.maskPublicIPs ? .on : .off

            accessory.addSubview(scopeBtn)
            accessory.addSubview(maskBtn)
            panel.accessoryView = accessory
            includeAllCheck = scopeBtn
            maskPrivacyCheck = maskBtn
        }

        guard panel.runModal() == .OK, let url = panel.url else {
            completion(.cancelled)
            return
        }
        let db = appState.db
        let locFilter = appState.locationFilter
        let overrides = appState.settings.appCategoryOverrides
        let includeAll = (includeAllCheck?.state == .on) || (locFilter == .allLocations)
        let maskSensitive = (maskPrivacyCheck?.state == .on)
        appState.collector.flushPendingAsync {
            db.runExportOnBackgroundQueue(work: { database in
                Self.writeExport(
                    format: format,
                    db: database,
                    locationFilter: locFilter,
                    overrides: overrides,
                    includeAllLocations: includeAll,
                    maskSensitiveInfo: maskSensitive,
                    to: url
                )
            }, completion: { errStr in
                if let errStr {
                    completion(.failed(errStr))
                } else {
                    completion(.saved(url))
                }
            })
        }
    }

    static func writeExport(
        format: ExportFormat,
        db: Database,
        locationFilter: LocationFilterSelection = .ispCountedOnly,
        overrides: [String: AppCategory] = [:],
        includeAllLocations: Bool = false,
        maskSensitiveInfo: Bool = false,
        to url: URL
    ) -> String? {
        do {
            switch format {
            case .dailySummaryCSV:
                let csv = generateDailySummaryCSV(db: db, locationFilter: locationFilter)
                try csv.write(to: url, atomically: true, encoding: .utf8)
            case .appDailyDetailCSV:
                let csv = generateAppDailyDetailCSV(db: db, locationFilter: locationFilter, overrides: overrides)
                try csv.write(to: url, atomically: true, encoding: .utf8)
            case .fullJSON:
                guard let data = generateFullJSON(
                    db: db,
                    locationFilter: locationFilter,
                    overrides: overrides,
                    includeAllLocations: includeAllLocations,
                    maskSensitiveInfo: maskSensitiveInfo
                ) else {
                    return "生成 JSON 数据失败"
                }
                try data.write(to: url, options: .atomic)
            }
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    static func escapeCSV(_ raw: String) -> String {
        var s = raw
        if let first = s.first, first == "=" || first == "+" || first == "-" || first == "@" || first == "\t" || first == "\r" {
            s = "'" + s
        }
        if s.contains(",") || s.contains("\"") || s.contains("\n") || s.contains("\r") || s.hasPrefix("'") {
            let escaped = s.replacingOccurrences(of: "\"", with: "\"\"")
            return "\"\(escaped)\""
        }
        return s
    }
}
