import Foundation

/// 三口径流量汇总 + 空闲时公网上传/下载累计（见 PRD-v2 1.5 与 PRD-v3 A3）
struct TrafficBucket: Equatable, Sendable, Codable {
    var wanUp: UInt64 = 0
    var wanDown: UInt64 = 0
    var lanUp: UInt64 = 0
    var lanDown: UInt64 = 0
    var totalUp: UInt64 = 0
    var totalDown: UInt64 = 0
    var idleWanUp: UInt64 = 0
    var idleWanDown: UInt64 = 0

    var unclassifiedUp: UInt64 {
        let classified = wanUp &+ lanUp
        return totalUp > classified ? (totalUp - classified) : 0
    }

    var unclassifiedDown: UInt64 {
        let classified = wanDown &+ lanDown
        return totalDown > classified ? (totalDown - classified) : 0
    }

    mutating func add(_ other: TrafficBucket) {
        wanUp &+= other.wanUp
        wanDown &+= other.wanDown
        lanUp &+= other.lanUp
        lanDown &+= other.lanDown
        totalUp &+= other.totalUp
        totalDown &+= other.totalDown
        idleWanUp &+= other.idleWanUp
        idleWanDown &+= other.idleWanDown
    }
}

/// 实时速率采样点（2s 粒度，保留最近 10 分钟环形缓冲）
struct RatePoint: Identifiable, Equatable, Sendable {
    var id: Int { timestampMs }
    let timestampMs: Int
    let date: Date
    var totalUpRate: Double
    var totalDownRate: Double
    var wanUpRate: Double
    var wanDownRate: Double
    var lanUpRate: Double
    var lanDownRate: Double
}

struct HourlyTrafficPoint: Identifiable, Equatable, Sendable {
    var id: Int { hourTs }
    let hourTs: Int
    var hourLabel: String
    var bucket: TrafficBucket

    var date: Date { Date(timeIntervalSince1970: TimeInterval(hourTs)) }
}

struct PeriodTrafficRow: Identifiable, Equatable, Sendable {
    var id: String { key }
    let key: String
    let label: String
    let startTs: Int
    var bucket: TrafficBucket
}

/// B4 应用流量表模型（支持先按 bundleId 再按 displayName 通用归并、空闲时上传、迷你趋势序列、代理展开子行）
struct AppUsageRow: Identifiable, Equatable, Sendable {
    var id: String {
        if let parent = parentProxyProcess {
            return "proxy_child::\(parent)::\(mergeKey)"
        }
        return mergeKey
    }

    var mergeKey: String {
        if ProxyDetector.isProxyCore(process) { return "proxy::\(process)" }
        if !bundleId.isEmpty { return "bundle::\(bundleId.lowercased())" }
        return "name::\(displayName)"
    }

    var process: String
    var memberProcesses: [String]
    var displayName: String
    var bundleId: String
    var path: String
    var category: AppCategory = .other
    var wanUp: UInt64
    var wanDown: UInt64
    var lanUp: UInt64
    var lanDown: UInt64
    var idleWanUp: UInt64 = 0
    var trendSparkline: [Double] = []
    var isProxiedEstimate: Bool = false
    var isUnattributedHistory: Bool = false
    var parentProxyProcess: String? = nil

    init(
        process: String,
        memberProcesses: [String]? = nil,
        displayName: String,
        bundleId: String,
        path: String,
        category: AppCategory = .other,
        wanUp: UInt64,
        wanDown: UInt64,
        lanUp: UInt64,
        lanDown: UInt64,
        idleWanUp: UInt64 = 0,
        trendSparkline: [Double] = [],
        isProxiedEstimate: Bool = false,
        isUnattributedHistory: Bool = false,
        parentProxyProcess: String? = nil
    ) {
        self.process = process
        self.memberProcesses = memberProcesses ?? [process]
        self.displayName = displayName
        self.bundleId = bundleId
        self.path = path
        self.category = category
        self.wanUp = wanUp
        self.wanDown = wanDown
        self.lanUp = lanUp
        self.lanDown = lanDown
        self.idleWanUp = idleWanUp
        self.trendSparkline = trendSparkline
        self.isProxiedEstimate = isProxiedEstimate
        self.isUnattributedHistory = isUnattributedHistory
        self.parentProxyProcess = parentProxyProcess
    }

    var isProxyBreakdownChild: Bool { parentProxyProcess != nil }
    var wanTotal: UInt64 { wanUp &+ wanDown }
    var lanTotal: UInt64 { lanUp &+ lanDown }
    var grandTotal: UInt64 { wanUp &+ wanDown &+ lanUp &+ lanDown }
}

/// U12 经代理应用归因估算记录（含空闲时经代理上传估算与 8 段迷你趋势）
struct ProxyAttributionRow: Identifiable, Equatable, Sendable {
    var id: String { "\(proxyProcess)|\(mergeKey)" }
    var mergeKey: String {
        if !bundleId.isEmpty { return "bundle::\(bundleId.lowercased())" }
        return "name::\(displayName)"
    }
    let proxyProcess: String
    var appProcess: String
    var displayName: String
    var bundleId: String
    var path: String
    var estWanUp: UInt64
    var estWanDown: UInt64
    var estIdleWanUp: UInt64 = 0
    var trendSparkline: [Double] = []
}

/// 实时活跃连接模型
struct ActiveConnection: Identifiable, Equatable, Sendable {
    let id: String
    let process: String
    let pid: Int32?
    let displayName: String
    let bundleId: String
    let path: String
    let interfaceName: String
    let proto: String
    let localEndpoint: String
    let localPort: String
    let remoteAddress: String
    let remotePort: String
    let state: String
    let isLAN: Bool
    let upRate: Double
    let downRate: Double
    let totalBytesOut: UInt64
    let totalBytesIn: UInt64
    var remoteHostname: String = ""
    var viaProxy: Bool = false
    var proxyChain: String = ""
}

/// A7 网络位置记录
struct NetworkLocationRecord: Identifiable, Equatable, Codable, Sendable {
    var id: String { locationId }
    let locationId: String
    var name: String
    var ssid: String
    var gatewayMAC: String
    var interfaceName: String
    var includeInISP: Bool
    var createdTs: Int
    var lastSeenTs: Int
}

/// 顶部网络环境切换器过滤模式（支持按固定宽带/手机热点/全部网络或合并后的单一场景筛选）
enum LocationFilterSelection: Hashable, Equatable, Sendable {
    case ispCountedOnly         // 仅固定宽带（自动排除手机热点与停机补算项）
    case hotspotOnly            // 仅手机热点（单独统计出门热点消耗）
    case allLocations           // 全部网络合计
    case single(String)         // 单个特定网络环境（自动合并同名历史拆分记录）

    var storageKey: String {
        switch self {
        case .ispCountedOnly: return "__ISP__"
        case .hotspotOnly: return "__HOTSPOT__"
        case .allLocations: return "__ALL__"
        case .single(let id): return id
        }
    }

    static func fromStorageKey(_ key: String) -> LocationFilterSelection {
        switch key {
        case "__ALL__": return .allLocations
        case "__HOTSPOT__": return .hotspotOnly
        case "__ISP__", "": return .ispCountedOnly
        default: return .single(key)
        }
    }
}

extension NetworkLocationRecord {
    func exportField(_ field: String, masked: Bool) -> String {
        guard masked else { return field }
        var value = field
        if !ssid.isEmpty {
            let replacement = Fmt.maskSSID(ssid, masked: true, preservePlaceholders: false)
            value = value.replacingOccurrences(of: ssid, with: replacement, options: .caseInsensitive)
        }
        return Fmt.maskIP(value, masked: true)
    }

    /// PDF 与 JSON 共用。先替换原始名字里的 SSID，再规范化括号，避免 SSID 本身包含括号时漏掉。
    func exportDisplayName(masked: Bool, canonical: Bool = false) -> String {
        var value = exportField(name, masked: masked)
        // 旧记录可能只有“热点 (设备名)”而没有独立 SSID。JSON 与 PDF 都保留括号内的脱敏。
        if masked && ssid.isEmpty,
           let open = value.firstIndex(where: { $0 == "(" || $0 == "（" }),
           let close = value.lastIndex(where: { $0 == ")" || $0 == "）" }), open < close {
            let range = value.index(after: open)..<close
            let inner = String(value[range])
            value.replaceSubrange(range, with: Fmt.maskSSID(inner, masked: true, preservePlaceholders: false))
        }
        if masked && gatewayMAC.count >= 5 {
            value = value.replacingOccurrences(of: String(gatewayMAC.suffix(5)), with: "••:••", options: .caseInsensitive)
        }
        return canonical ? Self.canonicalName(value) : value
    }

    /// 统一全角/半角括号与空白，用于合并同一网络因网关 ARP/SSID 授权先后产生的同名重复记录
    var canonicalDisplayName: String { Self.canonicalName(name) }

    private static func canonicalName(_ name: String) -> String {
        name.replacingOccurrences(of: "（", with: "(")
            .replacingOccurrences(of: "）", with: ")")
            .replacingOccurrences(of: " (", with: "(")
            .replacingOccurrences(of: "(", with: " (")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var isInternalGapBucket: Bool {
        locationId == "loc_unattributed_gap" || locationId == "loc_offline"
    }
}

/// A1 洞察结论模型
struct InsightDetailItem: Identifiable, Equatable, Sendable {
    var id: String { title }
    let level: InsightLevel
    let icon: String
    let title: String
    let detail: String
}

struct DailyInsightSummary: Equatable, Sendable {
    var level: InsightLevel = .normal
    var headline: String = "正在分析今日流量…"
    var avg7DayWanUp: UInt64 = 0
    var avg7DayWanDown: UInt64 = 0
    var items: [InsightDetailItem] = []
}

/// A2 上传突发事件模型
struct UploadEventAppSlice: Codable, Equatable, Identifiable, Sendable {
    var id: String { displayName }
    let process: String
    let displayName: String
    let bundleId: String
    let path: String
    let bytes: UInt64
    let isProxied: Bool
}

struct UploadEventDestSlice: Codable, Equatable, Identifiable, Sendable {
    var id: String { destKey }
    let destKey: String
    let serviceName: String
    let bytes: UInt64
    let isProxied: Bool
}

struct UploadEventRecord: Identifiable, Equatable, Sendable {
    let id: Int64
    let locationId: String
    var startTs: Int
    var endTs: Int
    var totalWanUp: UInt64
    var peakRateBps: Double
    var wasIdle: Bool
    var topApps: [UploadEventAppSlice]
    var topDestinations: [UploadEventDestSlice]
    var rateSeries: [Double]
    var isOngoing: Bool = false

    var durationSeconds: Int { max(1, endTs - startTs) }
    var startDate: Date { Date(timeIntervalSince1970: TimeInterval(startTs)) }
    var endDate: Date { Date(timeIntervalSince1970: TimeInterval(endTs)) }
}

/// A4 去向分析汇总模型
struct DestinationAppSlice: Identifiable, Equatable, Sendable {
    var id: String { displayName }
    let process: String
    let displayName: String
    let bundleId: String
    var wanUp: UInt64
    var wanDown: UInt64
}

struct DestinationSummaryRow: Identifiable, Equatable, Sendable {
    var id: String { destKey }
    let destKey: String             // 注册域名（如 icloud.com）或 /24 网段（如 203.0.113.0/24）
    var serviceName: String         // 常见服务名（如 "iCloud"、"OpenAI"），未知为空
    var isProxiedNode: Bool         // 代理服务器去向（注明：经代理，真实去向不可见）
    var wanUp: UInt64
    var wanDown: UInt64
    var firstSeenTs: Int
    var lastSeenTs: Int
    var apps: [DestinationAppSlice]

    var totalBytes: UInt64 { wanUp &+ wanDown }
}

struct DestinationHourlyPoint: Identifiable, Equatable, Sendable {
    var id: Int { hourTs }
    let hourTs: Int
    let wanUp: UInt64
    let wanDown: UInt64
}

/// A8 7×24 热力图单元格（weekday: 0=周一...6=周日，hour: 0...23）
struct HeatmapCell: Identifiable, Equatable, Sendable {
    var id: Int { weekday * 24 + hour }
    let weekday: Int
    let hour: Int
    var bucket: TrafficBucket

    var wanUpBytes: UInt64 {
        get { bucket.wanUp }
        set { bucket.wanUp = newValue }
    }

    init(weekday: Int, hour: Int, wanUpBytes: UInt64) {
        self.weekday = weekday
        self.hour = hour
        self.bucket = TrafficBucket(wanUp: wanUpBytes)
    }

    init(weekday: Int, hour: Int, bucket: TrafficBucket) {
        self.weekday = weekday
        self.hour = hour
        self.bucket = bucket
    }
}

/// 概览页「周期公网」可切换的统计范围
enum OverviewCycleMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case billingCycle = "billing"
    case calendarMonth = "month"
    case last7Days = "7d"
    case last30Days = "30d"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .billingCycle: return "本账单周期"
        case .calendarMonth: return "本自然月"
        case .last7Days: return "近 7 天"
        case .last30Days: return "近 30 天"
        }
    }
}

/// 概览页全宽趋势图时间跨度（覆盖秒级实时 1m/5m/10m 与中长周期 1h/7h/1天/7天/14天/30天）
enum OverviewTrendWindow: String, CaseIterable, Identifiable, Sendable {
    case m1 = "1m"
    case m5 = "5m"
    case m10 = "10m"
    case h1 = "1h"
    case h7 = "7h"
    case d1 = "1天"
    case d7 = "7天"
    case d14 = "14天"
    case d30 = "30天"

    var id: String { rawValue }

    var isLiveRateWindow: Bool {
        switch self {
        case .m1, .m5, .m10: return true
        default: return false
        }
    }

    var liveMinutes: Int {
        switch self {
        case .m1: return 1
        case .m5: return 5
        case .m10: return 10
        default: return 5
        }
    }

    var bucketSeconds: Int {
        switch self {
        case .m1, .m5, .m10: return 2
        case .h1: return 60
        case .h7: return 600
        case .d1: return 3600
        case .d7: return 6 * 3600
        case .d14: return 86400
        case .d30: return 86400
        }
    }

    var totalSlots: Int {
        switch self {
        case .m1: return 30
        case .m5: return 150
        case .m10: return 300
        case .h1: return 60
        case .h7: return 42
        case .d1: return 24
        case .d7: return 28
        case .d14: return 14
        case .d30: return 30
        }
    }
}

struct OverviewTrendPoint: Identifiable, Equatable, Sendable {
    var id: Int { slotTs }
    let slotTs: Int
    let endTs: Int
    let label: String
    let tooltipTitle: String
    var bucket: TrafficBucket

    var date: Date { Date(timeIntervalSince1970: TimeInterval(slotTs)) }
}

enum AppTimeRange: String, CaseIterable, Identifiable, Sendable {
    case today = "今天"
    case yesterday = "昨天"
    case last7Days = "近 7 天"
    case last30Days = "近 30 天"
    case billingCycle = "本账单周期"
    case custom = "自定义"

    var id: String { rawValue }
}

/// B1 侧边栏分组与十大功能页面
enum SidebarGroup: String, CaseIterable, Identifiable {
    case monitor = "监控"
    case analyze = "分析"
    case control = "管控"
    case misc = "更多"

    var id: String { rawValue }
}

enum DashboardSection: String, CaseIterable, Identifiable, Sendable {
    case overview = "概览"
    case connections = "实时连接"
    case apps = "应用"
    case destinations = "去向"
    case events = "事件"
    case history = "历史"
    case aiGuard = "AI 护航"
    case ipAudit = "IP 体检"
    case networkControl = "网络控制"
    case toolbox = "工具箱"
    case report = "报告"
    case settings = "设置"

    var id: String { rawValue }

    var group: SidebarGroup {
        switch self {
        case .overview, .connections: return .monitor
        case .apps, .destinations, .events, .history: return .analyze
        case .aiGuard, .ipAudit, .networkControl, .toolbox: return .control
        case .report, .settings: return .misc
        }
    }

    var icon: String {
        switch self {
        case .overview: return "gauge.with.dots.needle.33percent"
        case .connections: return "point.3.connected.trianglepath.dotted"
        case .apps: return "square.stack.3d.up"
        case .destinations: return "globe.asia.australia"
        case .events: return "bolt.horizontal.circle"
        case .history: return "chart.bar.xaxis"
        case .aiGuard: return "brain.head.profile"
        case .ipAudit: return "shield.lefthalf.filled.badge.checkmark"
        case .networkControl: return "slider.horizontal.3"
        case .toolbox: return "wrench.and.screwdriver"
        case .report: return "doc.richtext"
        case .settings: return "gearshape"
        }
    }

    var shortcutKey: Character? {
        switch self {
        case .overview: return "1"
        case .connections: return "2"
        case .apps: return "3"
        case .destinations: return "4"
        case .events: return "5"
        case .history: return "6"
        case .aiGuard: return "7"
        case .ipAudit: return "8"
        case .networkControl: return "9"
        case .toolbox: return "t"
        case .report: return "0"
        case .settings: return ","
        }
    }
}
