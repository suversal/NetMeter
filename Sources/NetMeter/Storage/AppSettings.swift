import Foundation

enum MenuBarDisplayMode: String, Codable, CaseIterable, Identifiable, Sendable {
    static let spectrumBarCount = 11

    case graphAndDualLine = "graphDualLine"
    case dualLine = "dualLine"
    case wanUploadOnly = "wanUpload"
    case iconOnly = "iconOnly"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .graphAndDualLine: return "实时频谱 + 双行速率"
        case .dualLine: return "双行速率（上传与下载）"
        case .wanUploadOnly: return "仅上传速率"
        case .iconOnly: return "仅图标"
        }
    }
}

enum BandwidthUnitFormat: String, Codable, CaseIterable, Identifiable, Sendable {
    case bytesPerSec = "bytes"
    case bitsPerSec = "bits"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .bytesPerSec: return "字节/秒 (MB/s)"
        case .bitsPerSec: return "比特/秒 (Mbps)"
        }
    }

    var shortTitle: String {
        switch self {
        case .bytesPerSec: return "MB/s · KB/s"
        case .bitsPerSec: return "Mbps · Kbps"
        }
    }
}

enum PopoverChartStyle: String, Codable, CaseIterable, Identifiable, Sendable {
    case centeredBars = "centeredBars"
    case smoothArea = "smoothArea"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .centeredBars: return "双向频谱"
        case .smoothArea: return "平滑曲线"
        }
    }
}

enum AccentPalette: String, Codable, CaseIterable, Identifiable, Sendable {
    case classicOrangeBlue = "classic"
    case istatPinkBlue = "istatPinkBlue"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .classicOrangeBlue: return "经典橙蓝"
        case .istatPinkBlue: return "霓虹粉蓝"
        }
    }
}

enum PopoverTabSelection: String, Codable, CaseIterable, Identifiable, Sendable {
    case liveNetwork = "live"
    case reconcile = "reconcile"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .liveNetwork: return "实时监控"
        case .reconcile: return "流量统计"
        }
    }
}

enum PopoverProcessSortMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case liveRate = "liveRate"
    case todayWanTotal = "todayWan"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .liveRate: return "实时网速"
        case .todayWanTotal: return "今日累计"
        }
    }
}

enum PingTargetPreset: String, Codable, CaseIterable, Identifiable, Sendable {
    case gateway = "gateway"
    case aliDNS = "223.5.5.5"
    case custom = "custom"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .gateway: return "网关"
        case .aliDNS: return "223.5.5.5"
        case .custom: return "自定义"
        }
    }
}

enum RateScopeMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case totalInterface = "total"
    case wanOnly = "wan"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .totalInterface: return "全部流量（含局域网）"
        case .wanOnly: return "仅公网流量"
        }
    }
}

enum FlowRefreshMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case adaptive = "adaptive"
    case fast3s = "3s"
    case standard5s = "5s"
    case eco10s = "10s"
    case ultraLowPower = "ultra_low_power"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .adaptive: return "智能自适应（推荐）"
        case .fast3s: return "高频（3 秒）"
        case .standard5s: return "标准（5 秒）"
        case .eco10s: return "节能（10 秒）"
        case .ultraLowPower: return "极简省电（仅开窗分析进程）"
        }
    }

    var baseInterval: TimeInterval {
        switch self {
        case .adaptive: return 5.0
        case .fast3s: return 3.0
        case .standard5s: return 5.0
        case .eco10s: return 10.0
        case .ultraLowPower: return 2.0
        }
    }

    var summaryDescription: String {
        switch self {
        case .adaptive:
            return "智能自适应：开窗时 2–5 秒高频刷新；关窗后台自动降为 10–20 秒低功耗采样，兼顾完整应用/域名记账与省电。"
        case .fast3s:
            return "高频（3 秒）：开窗 3 秒、关窗后台 10 秒采样，适合精细排查短连接。"
        case .standard5s:
            return "标准（5 秒）：开窗 5 秒、关窗后台 10 秒采样，均衡日常使用。"
        case .eco10s:
            return "节能（10 秒）：前后台统一每 10 秒归因一次，显著降低 CPU 占用。"
        case .ultraLowPower:
            return "极简省电：弹窗与主窗口关闭期间停止后台进程级采样（接近 iStat 极低功耗），仅记录整机总流量；打开窗口后立即恢复实时进程与域名分析。"
        }
    }
}

struct AppSettingsData: Codable, Equatable, Sendable {
    // 通用（默认锚定「仅公网流量」，与宽带对账核心定位及弹窗/概览保持全局一致）
    var menuBarMode: MenuBarDisplayMode = .dualLine
    var rateScope: RateScopeMode = .wanOnly
    var interfaceSampleSeconds: Int = 1
    var flowRefreshMode: FlowRefreshMode = .adaptive
    var reverseDNSEnabled: Bool = true

    // 计费
    var billingStartDay: Int = 1
    var overviewCycleMode: OverviewCycleMode = .billingCycle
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

    // A10 全局快捷键打开 Popover（默认关闭，用户主动开启后使用 ⌥⌘N：keyCode 45 = 'N'，modifiers option+command）
    var globalHotKeyEnabled: Bool = false
    var globalHotKeyCode: UInt32 = 45       // kVK_ANSI_N
    var globalHotKeyModifiers: UInt32 = 0x0900  // cmdKey (0x0100) | optionKey (0x0800)

    // A11 手动输入的运营商/路由器总上行账单 GB（当路由器未开 UPnP 时用于对账占比计算）
    var manualRouterWanUploadGB: Double? = nil

    // 网络：自定义局域网 CIDR 列表
    var customLANCIDRs: [String] = []

    // v3.5 iStat 风格视觉与实时诊断定制
    static let supportedPopoverTopCounts: [Int] = [3, 5, 8, 10, 12, 15]

    var bandwidthUnit: BandwidthUnitFormat = .bytesPerSec
    var chartStyle: PopoverChartStyle = .centeredBars
    var accentPalette: AccentPalette = .classicOrangeBlue
    var popoverSelectedTab: PopoverTabSelection = .liveNetwork
    var popoverProcessSort: PopoverProcessSortMode = .liveRate
    var popoverTopCount: Int = 5
    var maskPublicIPs: Bool = false
    var pingPreset: PingTargetPreset = .gateway
    var customPingHost: String = "1.1.1.1"

    // 手机热点防偷跑看门狗与单次会话提醒阈值
    var hotspotGuardEnabled: Bool = true
    var hotspotSessionAlertMB: Double = 200.0

    // 智能场景贴心提醒（均受总开关/独立开关控制并带防抖冷却）
    var alertIdleSummaryEnabled: Bool = true
    var alertLargeTransferDoneEnabled: Bool = true
    var alertAIRouteDriftEnabled: Bool = true
    var alertNewPublicWifiEnabled: Bool = true
    var alertNewProcessHeavyTrafficEnabled: Bool = true
    var alertNetworkRecoveryEnabled: Bool = true

    // 站点专属监控关注列表（支持精确域名或主域名后缀）
    var pinnedMonitorDomains: [String] = []

    // 在程序坞 (Dock) 与 Command+Tab 应用切换器中显示完整应用图标（默认开启）
    var showInDock: Bool = true

    var clampedPopoverTopCount: Int {
        min(15, max(3, popoverTopCount))
    }

    var parsedCustomRules: [CIDRRule] {
        customLANCIDRs.compactMap { CIDRRule.parse($0) }
    }

    init() {}

    /// 向前/向后兼容解码（保证从 v2/v3 settings_v2 JSON 平滑读取所有已有配置，新增 v3.5 字段自动使用默认值）
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        menuBarMode = (try? c.decodeIfPresent(MenuBarDisplayMode.self, forKey: .menuBarMode)) ?? .dualLine
        rateScope = (try? c.decodeIfPresent(RateScopeMode.self, forKey: .rateScope)) ?? .wanOnly
        interfaceSampleSeconds = (try? c.decodeIfPresent(Int.self, forKey: .interfaceSampleSeconds)) ?? 1
        flowRefreshMode = (try? c.decodeIfPresent(FlowRefreshMode.self, forKey: .flowRefreshMode)) ?? .adaptive
        reverseDNSEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .reverseDNSEnabled)) ?? true

        billingStartDay = (try? c.decodeIfPresent(Int.self, forKey: .billingStartDay)) ?? 1
        overviewCycleMode = (try? c.decodeIfPresent(OverviewCycleMode.self, forKey: .overviewCycleMode)) ?? .billingCycle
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

        bandwidthUnit = (try? c.decodeIfPresent(BandwidthUnitFormat.self, forKey: .bandwidthUnit)) ?? .bytesPerSec
        chartStyle = (try? c.decodeIfPresent(PopoverChartStyle.self, forKey: .chartStyle)) ?? .centeredBars
        accentPalette = (try? c.decodeIfPresent(AccentPalette.self, forKey: .accentPalette)) ?? .classicOrangeBlue
        popoverSelectedTab = (try? c.decodeIfPresent(PopoverTabSelection.self, forKey: .popoverSelectedTab)) ?? .liveNetwork
        popoverProcessSort = (try? c.decodeIfPresent(PopoverProcessSortMode.self, forKey: .popoverProcessSort)) ?? .liveRate
        let rawTopCount = (try? c.decodeIfPresent(Int.self, forKey: .popoverTopCount)) ?? 5
        popoverTopCount = min(15, max(3, rawTopCount))
        maskPublicIPs = (try? c.decodeIfPresent(Bool.self, forKey: .maskPublicIPs)) ?? false
        pingPreset = (try? c.decodeIfPresent(PingTargetPreset.self, forKey: .pingPreset)) ?? .gateway
        customPingHost = (try? c.decodeIfPresent(String.self, forKey: .customPingHost)) ?? "1.1.1.1"
        hotspotGuardEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .hotspotGuardEnabled)) ?? true
        hotspotSessionAlertMB = (try? c.decodeIfPresent(Double.self, forKey: .hotspotSessionAlertMB)) ?? 200.0
        alertIdleSummaryEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .alertIdleSummaryEnabled)) ?? true
        alertLargeTransferDoneEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .alertLargeTransferDoneEnabled)) ?? true
        alertAIRouteDriftEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .alertAIRouteDriftEnabled)) ?? true
        alertNewPublicWifiEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .alertNewPublicWifiEnabled)) ?? true
        alertNewProcessHeavyTrafficEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .alertNewProcessHeavyTrafficEnabled)) ?? true
        alertNetworkRecoveryEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .alertNetworkRecoveryEnabled)) ?? true
        pinnedMonitorDomains = (try? c.decodeIfPresent([String].self, forKey: .pinnedMonitorDomains)) ?? []
        showInDock = (try? c.decodeIfPresent(Bool.self, forKey: .showInDock)) ?? true
    }
}
