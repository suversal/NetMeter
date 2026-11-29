import AppKit
import Foundation

enum ExportFormat: Sendable {
    case dailySummaryCSV
    case appDailyDetailCSV
    case fullJSON
}

enum TrafficExporter {
    /// UTF-8 BOM，确保 macOS 上的 Microsoft Excel 与 Apple Numbers 直接打开中文列名不乱码
    private static let utf8BOM = "\u{FEFF}"

    static func generateDailySummaryCSV(db: Database) -> String {
        let allHours = db.queryAllTotalsHoursForExport()
        var dayMap: [String: TrafficBucket] = [:]
        for (hTs, b) in allHours {
            let k = Fmt.dayKeyFormatter.string(from: Date(timeIntervalSince1970: TimeInterval(hTs)))
            dayMap[k, default: TrafficBucket()].add(b)
        }

        var lines: [String] = []
        lines.append([
            "日期",
            "公网上传(GB)", "公网下载(GB)",
            "局域网上传(GB)", "局域网下载(GB)",
            "未归类上传(GB)", "未归类下载(GB)",
            "网卡总上传(GB)", "网卡总下载(GB)",
            "公网上传(字节)", "公网下载(字节)",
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
                Fmt.gbString(b.lanUp, digits: 4),
                Fmt.gbString(b.lanDown, digits: 4),
                Fmt.gbString(b.unclassifiedUp, digits: 4),
                Fmt.gbString(b.unclassifiedDown, digits: 4),
                Fmt.gbString(b.totalUp, digits: 4),
                Fmt.gbString(b.totalDown, digits: 4),
                String(b.wanUp),
                String(b.wanDown),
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

    static func generateAppDailyDetailCSV(db: Database) -> String {
        let allUsage = db.queryAllUsageHoursForExport()

        struct DayAppKey: Hashable {
            let day: String
            let process: String
        }
        var grouped: [DayAppKey: AppUsageRow] = [:]
        for (hTs, r) in allUsage {
            let dKey = Fmt.dayKeyFormatter.string(from: Date(timeIntervalSince1970: TimeInterval(hTs)))
            let key = DayAppKey(day: dKey, process: r.process)
            if var existing = grouped[key] {
                existing.wanUp &+= r.wanUp
                existing.wanDown &+= r.wanDown
                existing.lanUp &+= r.lanUp
                existing.lanDown &+= r.lanDown
                if existing.bundleId.isEmpty && !r.bundleId.isEmpty { existing.bundleId = r.bundleId }
                if existing.path.isEmpty && !r.path.isEmpty { existing.path = r.path }
                grouped[key] = existing
            } else {
                grouped[key] = r
            }
        }

        let sortedKeys = grouped.keys.sorted { a, b in
            if a.day != b.day { return a.day < b.day }
            let wa = grouped[a]?.wanUp ?? 0
            let wb = grouped[b]?.wanUp ?? 0
            if wa != wb { return wa > wb }
            return a.process < b.process
        }

        var lines: [String] = []
        lines.append([
            "日期", "应用名称", "进程名", "BundleID",
            "公网上传(GB)", "公网下载(GB)",
            "局域网上传(GB)", "局域网下载(GB)",
            "公网上传(字节)", "公网下载(字节)",
            "局域网上传(字节)", "局域网下载(字节)"
        ].joined(separator: ","))

        for key in sortedKeys {
            guard let r = grouped[key] else { continue }
            let fields: [String] = [
                key.day,
                escapeCSV(r.displayName),
                escapeCSV(r.process),
                escapeCSV(r.bundleId),
                Fmt.gbString(r.wanUp, digits: 4),
                Fmt.gbString(r.wanDown, digits: 4),
                Fmt.gbString(r.lanUp, digits: 4),
                Fmt.gbString(r.lanDown, digits: 4),
                String(r.wanUp),
                String(r.wanDown),
                String(r.lanUp),
                String(r.lanDown)
            ]
            lines.append(fields.joined(separator: ","))
        }
        return utf8BOM + lines.joined(separator: "\r\n") + "\r\n"
    }

    static func generateFullJSON(db: Database) -> Data? {
        struct DailyRecord: Codable {
            let date: String
            let wanUploadBytes: UInt64
            let wanDownloadBytes: UInt64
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
            let process: String
            let bundleId: String
            let wanUploadBytes: UInt64
            let wanDownloadBytes: UInt64
            let lanUploadBytes: UInt64
            let lanDownloadBytes: UInt64
        }

        struct ExportPayload: Codable {
            let app: String
            let version: String
            let exportedAt: Date
            let unitStandard: String
            let accountingNote: String
            let dailySummary: [DailyRecord]
            let appDailyBreakdown: [AppDailyRecord]
        }

        let allHours = db.queryAllTotalsHoursForExport()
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
                lanUploadBytes: b.lanUp,
                lanDownloadBytes: b.lanDown,
                unclassifiedUploadBytes: b.unclassifiedUp,
                unclassifiedDownloadBytes: b.unclassifiedDown,
                totalUploadBytes: b.totalUp,
                totalDownloadBytes: b.totalDown
            )
        }

        let allUsage = db.queryAllUsageHoursForExport()
        struct Key: Hashable { let d: String; let p: String }
        var appMap: [Key: AppUsageRow] = [:]
        for (hTs, r) in allUsage {
            let dKey = Fmt.dayKeyFormatter.string(from: Date(timeIntervalSince1970: TimeInterval(hTs)))
            let key = Key(d: dKey, p: r.process)
            if var ex = appMap[key] {
                ex.wanUp &+= r.wanUp
                ex.wanDown &+= r.wanDown
                ex.lanUp &+= r.lanUp
                ex.lanDown &+= r.lanDown
                appMap[key] = ex
            } else {
                appMap[key] = r
            }
        }
        let appBreakdown = appMap.keys.sorted {
            $0.d != $1.d ? ($0.d < $1.d) : ($0.p < $1.p)
        }.compactMap { k -> AppDailyRecord? in
            guard let r = appMap[k] else { return nil }
            return AppDailyRecord(
                date: k.d,
                displayName: r.displayName,
                process: r.process,
                bundleId: r.bundleId,
                wanUploadBytes: r.wanUp,
                wanDownloadBytes: r.wanDown,
                lanUploadBytes: r.lanUp,
                lanDownloadBytes: r.lanDown
            )
        }

        let payload = ExportPayload(
            app: "NetMeter",
            version: "3.0.0",
            exportedAt: Date(),
            unitStandard: "十进制 (1 GB = 1,000,000,000 Bytes)",
            accountingNote: "公网 = 可追溯公网连接增量之和；局域网 = 私网/链路本地/自定义CIDR连接增量之和；未归类 = 物理网卡总计 - 公网 - 局域网。",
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
        completion: @escaping @MainActor @Sendable (URL?) -> Void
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
            completion(nil)
            return
        }
        let db = appState.db
        appState.collector.flushPendingAsync {
            db.runExportOnBackgroundQueue(work: { database in
                Self.writeExport(format: format, db: database, to: url)
            }, completion: { ok in
                completion(ok ? url : nil)
            })
        }
    }

    static func writeExport(format: ExportFormat, db: Database, to url: URL) -> Bool {
        do {
            switch format {
            case .dailySummaryCSV:
                let csv = generateDailySummaryCSV(db: db)
                try csv.write(to: url, atomically: true, encoding: .utf8)
            case .appDailyDetailCSV:
                let csv = generateAppDailyDetailCSV(db: db)
                try csv.write(to: url, atomically: true, encoding: .utf8)
            case .fullJSON:
                guard let data = generateFullJSON(db: db) else { return false }
                try data.write(to: url, options: .atomic)
            }
            return true
        } catch {
            return false
        }
    }

    private static func escapeCSV(_ s: String) -> String {
        if s.contains(",") || s.contains("\"") || s.contains("\n") || s.contains("\r") {
            let escaped = s.replacingOccurrences(of: "\"", with: "\"\"")
            return "\"\(escaped)\""
        }
        return s
    }
}
