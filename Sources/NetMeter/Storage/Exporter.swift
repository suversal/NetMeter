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

    private static func mergedDailyAppUsage(
        db: Database,
        locationFilter: LocationFilterSelection,
        overrides: [String: AppCategory]
    ) -> [(day: String, row: AppUsageRow)] {
        let allUsage = db.queryAllUsageHoursForExport(locationFilter: locationFilter)
        let allAttrs = db.queryAllProxyAttributionHoursForExport(locationFilter: locationFilter)

        var rawByDay: [String: [AppUsageRow]] = [:]
        var attrsByDay: [String: [ProxyAttributionRow]] = [:]
        var allDays = Set<String>()

        for (hTs, r) in allUsage {
            let dKey = Fmt.dayKeyFormatter.string(from: Date(timeIntervalSince1970: TimeInterval(hTs)))
            allDays.insert(dKey)
            rawByDay[dKey, default: []].append(r)
        }
        for (hTs, a) in allAttrs {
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
        let mergedRows = mergedDailyAppUsage(db: db, locationFilter: locationFilter, overrides: overrides)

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
        overrides: [String: AppCategory] = [:]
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

        struct ExportPayload: Codable {
            let app: String
            let version: String
            let exportedAt: Date
            let locationFilter: String
            let unitStandard: String
            let accountingNote: String
            let dailySummary: [DailyRecord]
            let appDailyBreakdown: [AppDailyRecord]
        }

        let allHours = db.queryAllTotalsHoursForExport(locationFilter: locationFilter)
        var dayMap: [String: TrafficBucket] = [:]
        for (hTs, b) in allHours {
            let k = Fmt.dayKeyFormatter.string(from: Date(timeIntervalSince1970: TimeInterval(hTs)))
            dayMap[k, default: TrafficBucket()].add(b)
        }
        let dailySummary = dayMap.keys.sorted().map { k -> DailyRecord in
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

        let mergedApps = mergedDailyAppUsage(db: db, locationFilter: locationFilter, overrides: overrides)
        let appBreakdown = mergedApps.map { item -> AppDailyRecord in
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

        let payload = ExportPayload(
            app: "NetMeter",
            version: "3.5.0",
            exportedAt: Date(),
            locationFilter: locationFilter.storageKey,
            unitStandard: "十进制 (1 GB = 1,000,000,000 Bytes)",
            accountingNote: "公网 = 可追溯公网连接增量之和（经本地代理流量已按标准归因引擎合入真实客户端且守恒不重计）；局域网 = 私网/链路本地/自定义CIDR连接增量之和；未归类 = 物理网卡总计 - 公网 - 局域网。",
            dailySummary: dailySummary,
            appDailyBreakdown: appBreakdown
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

        switch format {
        case .dailySummaryCSV:
            panel.title = "导出按日汇总 CSV"
            panel.nameFieldStringValue = "NetMeter-按日汇总-\(stamp).csv"
        case .appDailyDetailCSV:
            panel.title = "导出按应用按日明细 CSV"
            panel.nameFieldStringValue = "NetMeter-应用明细-\(stamp).csv"
        case .fullJSON:
            panel.title = "导出完整 JSON 数据"
            panel.nameFieldStringValue = "NetMeter-完整导出-\(stamp).json"
        }

        guard panel.runModal() == .OK, let url = panel.url else {
            completion(.cancelled)
            return
        }
        let db = appState.db
        let locFilter = appState.locationFilter
        let overrides = appState.settings.appCategoryOverrides
        appState.collector.flushPendingAsync {
            db.runExportOnBackgroundQueue(work: { database in
                Self.writeExport(format: format, db: database, locationFilter: locFilter, overrides: overrides, to: url)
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
                guard let data = generateFullJSON(db: db, locationFilter: locationFilter, overrides: overrides) else {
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
