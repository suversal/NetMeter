import Foundation

enum MenuBarDisplayMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case dualLine = "dualLine"
    case wanUploadOnly = "wanUpload"
    case iconOnly = "iconOnly"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .dualLine: return "双行速率（↑ 上传 / ↓ 下载）"
        case .wanUploadOnly: return "仅公网上传速率"
        case .iconOnly: return "仅显示图标"
        }
    }
}

enum RateScopeMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case totalInterface = "total"
    case wanOnly = "wan"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .totalInterface: return "网卡总计（含局域网）"
        case .wanOnly: return "仅公网"
        }
    }
}

enum FlowRefreshMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case adaptive = "adaptive"
    case fast3s = "3s"
    case standard5s = "5s"
    case eco10s = "10s"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .adaptive: return "智能自适应（活跃 2 秒 / 空闲 5 秒）"
        case .fast3s: return "高频（每 3 秒）"
        case .standard5s: return "标准（每 5 秒）"
        case .eco10s: return "节能（每 10 秒）"
        }
    }

    var baseInterval: TimeInterval {
        switch self {
        case .adaptive: return 5.0
        case .fast3s: return 3.0
        case .standard5s: return 5.0
        case .eco10s: return 10.0
        }
    }
}

struct AppSettingsData: Codable, Equatable, Sendable {
    // 通用
    var menuBarMode: MenuBarDisplayMode = .dualLine
    var rateScope: RateScopeMode = .totalInterface
    var interfaceSampleSeconds: Int = 2
    var flowRefreshMode: FlowRefreshMode = .adaptive
    var reverseDNSEnabled: Bool = true

    // 计费
    var billingStartDay: Int = 1
    var monthlyWanUploadQuotaGB: Double? = nil
    var monthlyWanDownloadQuotaGB: Double? = nil
    var dailyWanUploadQuotaGB: Double? = nil

    // 告警
    var alertsEnabled: Bool = true
    var uploadAlertThresholdMbps: Double = 20.0
    var uploadAlertDurationMinutes: Int = 3
    var quotaAlertEnabled: Bool = true

    // A2 上传突发事件检测（默认 ≥ 1 Mbps 持续 ≥ 60s）
    var eventThresholdMbps: Double = 1.0
    var eventMinDurationSeconds: Int = 60

    // A3 无人值守检测阈值（默认 300s = 5 分钟；支持调试开关缩短如 5 秒以便快速验证）
    var idleThresholdSeconds: Int = 300

    // A5 用户手动覆盖的应用分类映射 (key = bundleId 或 displayName)
    var appCategoryOverrides: [String: AppCategory] = [:]

    // A7 当前选中的统计位置过滤
    var selectedLocationFilterKey: String = "__ISP__"

    // A9 每日/每周摘要通知
    var dailySummaryNotificationEnabled: Bool = false
    var weeklySummaryNotificationEnabled: Bool = false

    // A10 全局快捷键打开 Popover（默认 ⌥⌘N：keyCode 45 = 'N'，modifiers option+command）
    var globalHotKeyEnabled: Bool = true
    var globalHotKeyCode: UInt32 = 45       // kVK_ANSI_N
    var globalHotKeyModifiers: UInt32 = 0x0900  // cmdKey (0x0100) | optionKey (0x0800)

    // A11 手动输入的运营商/路由器总上行账单 GB（当路由器未开 UPnP 时用于对账占比计算）
    var manualRouterWanUploadGB: Double? = nil

    // 网络：自定义局域网 CIDR 列表
    var customLANCIDRs: [String] = []

    var parsedCustomRules: [CIDRRule] {
        customLANCIDRs.compactMap { CIDRRule.parse($0) }
    }

    init() {}

    /// 向前/向后兼容解码（保证从 v2 settings_v2 JSON 平滑读取所有已有配置，新增 v3 字段自动使用默认值）
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        menuBarMode = (try? c.decodeIfPresent(MenuBarDisplayMode.self, forKey: .menuBarMode)) ?? .dualLine
        rateScope = (try? c.decodeIfPresent(RateScopeMode.self, forKey: .rateScope)) ?? .totalInterface
        interfaceSampleSeconds = (try? c.decodeIfPresent(Int.self, forKey: .interfaceSampleSeconds)) ?? 2
        flowRefreshMode = (try? c.decodeIfPresent(FlowRefreshMode.self, forKey: .flowRefreshMode)) ?? .adaptive
        reverseDNSEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .reverseDNSEnabled)) ?? true

        billingStartDay = (try? c.decodeIfPresent(Int.self, forKey: .billingStartDay)) ?? 1
        monthlyWanUploadQuotaGB = try? c.decodeIfPresent(Double.self, forKey: .monthlyWanUploadQuotaGB)
        monthlyWanDownloadQuotaGB = try? c.decodeIfPresent(Double.self, forKey: .monthlyWanDownloadQuotaGB)
        dailyWanUploadQuotaGB = try? c.decodeIfPresent(Double.self, forKey: .dailyWanUploadQuotaGB)

        alertsEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .alertsEnabled)) ?? true
        uploadAlertThresholdMbps = (try? c.decodeIfPresent(Double.self, forKey: .uploadAlertThresholdMbps)) ?? 20.0
        uploadAlertDurationMinutes = (try? c.decodeIfPresent(Int.self, forKey: .uploadAlertDurationMinutes)) ?? 3
        quotaAlertEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .quotaAlertEnabled)) ?? true

        eventThresholdMbps = (try? c.decodeIfPresent(Double.self, forKey: .eventThresholdMbps)) ?? 1.0
        eventMinDurationSeconds = (try? c.decodeIfPresent(Int.self, forKey: .eventMinDurationSeconds)) ?? 60
        idleThresholdSeconds = (try? c.decodeIfPresent(Int.self, forKey: .idleThresholdSeconds)) ?? 300
        appCategoryOverrides = (try? c.decodeIfPresent([String: AppCategory].self, forKey: .appCategoryOverrides)) ?? [:]
        selectedLocationFilterKey = (try? c.decodeIfPresent(String.self, forKey: .selectedLocationFilterKey)) ?? "__ISP__"
        dailySummaryNotificationEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .dailySummaryNotificationEnabled)) ?? false
        weeklySummaryNotificationEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .weeklySummaryNotificationEnabled)) ?? false
        globalHotKeyEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .globalHotKeyEnabled)) ?? true
        globalHotKeyCode = (try? c.decodeIfPresent(UInt32.self, forKey: .globalHotKeyCode)) ?? 45
        globalHotKeyModifiers = (try? c.decodeIfPresent(UInt32.self, forKey: .globalHotKeyModifiers)) ?? 0x0900
        manualRouterWanUploadGB = try? c.decodeIfPresent(Double.self, forKey: .manualRouterWanUploadGB)
        customLANCIDRs = (try? c.decodeIfPresent([String].self, forKey: .customLANCIDRs)) ?? []
    }
}
