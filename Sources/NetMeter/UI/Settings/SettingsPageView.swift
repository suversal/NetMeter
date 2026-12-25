import AppKit
import ServiceManagement
import SwiftUI

/// v3 系统设置与管理页面（100% 采用 DS.* 设计系统 Token，涵盖通用/A10全局热键、A2/A3/A9检测与通知、计费配额、A7网络位置/A11路由器UPnP对账/A12局域网设备发现、A6报告与数据导出、三口径说明）
struct SettingsPageView: View {
    @ObservedObject var appState: AppState
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dsPalette) private var dsPalette
    @Environment(\.dsBandwidthUnit) private var dsBandwidthUnit

    private struct StatusBannerState: Equatable {
        let message: String
        let isError: Bool
    }

    enum Category: String, CaseIterable, Identifiable {
        case general = "通用与外观"
        case detectionAndBilling = "提醒与配额"
        case network = "网络位置"
        case data = "数据与危险区"
        case about = "关于"
        var id: String { rawValue }
    }

    @State private var selectedCategory: Category = .general
    @State private var launchAtLogin: Bool = LoginItemManager.isEnabled

    // 配额与手动路由器对账文本状态
    @State private var monthlyUpQuotaText: String = ""
    @State private var monthlyDownQuotaText: String = ""
    @State private var dailyUpQuotaText: String = ""
    @State private var manualRouterUpGBText: String = ""

    // 网络位置重命名缓冲
    @State private var locationDraftNames: [String: String] = [:]

    // A11 UPnP 状态 & A12 局域网设备扫描状态
    @State private var isQueryingUPnP: Bool = false
    @State private var upnpResult: UPnPRouterResult? = nil
    @State private var upnpErrorText: String? = nil

    @State private var isScanningLAN: Bool = false
    @State private var lanDevices: [LANDeviceItem] = []
    @State private var hasScannedLAN: Bool = false

    // 自定义 CIDR 输入
    @State private var newCIDRInput: String = ""
    @State private var cidrErrorMessage: String? = nil

    // 导出与清空状态
    @State private var lastExportedURL: URL? = nil
    @State private var statusBanner: StatusBannerState? = nil
    @State private var showResetConfirm: Bool = false

    private static func parseValidPositiveGB(_ raw: String) -> Double? {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let val = Double(t), val.isFinite, val > 0, val <= 1_000_000 else {
            return nil
        }
        return val
    }

    var body: some View {
        VStack(spacing: 0) {
            categorySubbar
            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: DS.Space.md) {
                    if let banner = statusBanner {
                        let bannerColor = banner.isError ? DS.Colors.statusAnomaly : DS.Colors.statusNormal
                        HStack(spacing: DS.Space.xs) {
                            Image(systemName: banner.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                                .foregroundStyle(bannerColor)
                            Text(verbatim: banner.message)
                                .font(DS.Typography.secondaryMedium)
                                .foregroundStyle(banner.isError ? DS.Colors.statusAnomaly : .primary)
                            Spacer()
                            if !banner.isError, let url = lastExportedURL {
                                Button("在访达中显示") {
                                    NSWorkspace.shared.activateFileViewerSelecting([url])
                                }
                                .font(DS.Typography.secondaryMedium)
                            }
                            Button {
                                statusBanner = nil
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 10))
                            }
                            .buttonStyle(.plain)
                            .dsPointingHand()
                            .accessibilityLabel("关闭提示条")
                        }
                        .padding(DS.Space.sm)
                        .background(bannerColor.opacity(0.12), in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
                    }

                    switch selectedCategory {
                    case .general:
                        istatCustomizationCard
                        generalAndHotKeyCard
                    case .detectionAndBilling:
                        billingCard
                        detectionAndNotificationsCard
                    case .network:
                        locationsCard
                        networkCIDRCard
                        lanToolRedirectBanner
                        routerReconcileCard
                    case .data:
                        dataAndReportCard
                    case .about:
                        aboutCard
                    }
                }
                .padding(DS.Space.md)
            }
        }
        .onAppear {
            syncTextFromSettings()
            syncLocationDrafts()
            launchAtLogin = LoginItemManager.isEnabled
        }
        .onChange(of: appState.knownLocations) { _, _ in
            syncLocationDrafts()
        }
        .onDisappear {
            commitPendingLocationRenamesSilently()
        }
        .alert("确认清除所有历史流量数据？", isPresented: $showResetConfirm) {
            Button("取消", role: .cancel) {}
            Button("确认清除", role: .destructive) {
                appState.collector.resetAllDataAsync { ok in
                    if ok {
                        appState.resetRuntimeUIAfterClear()
                        appState.refreshAggregatedStatsAsync()
                        lastExportedURL = nil
                        statusBanner = StatusBannerState(
                            message: "已清空所有统计数据，从当前时刻重新开始累计。",
                            isError: false
                        )
                    } else {
                        appState.refreshAggregatedStatsAsync()
                        lastExportedURL = nil
                        statusBanner = StatusBannerState(
                            message: "清空数据时数据库繁忙或写入失败，请稍后重试。",
                            isError: true
                        )
                    }
                }
            }
        } message: {
            Text("此操作将永久删除分钟级、小时级、应用、去向及突发事件历史记录（不会删除网络位置与自定义网段），操作不可恢复。")
        }
    }

    private var lanToolRedirectBanner: some View {
        DSCard(padding: DS.Space.md) {
            HStack(spacing: DS.Space.sm) {
                Image(systemName: "desktopcomputer.and.macbook")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(DS.Colors.download)
                VStack(alignment: .leading, spacing: 2) {
                    Text("局域网同网设备发现与远程开机 (WoL)")
                        .font(DS.Typography.bodyMedium)
                    Text("已整合至「工具箱 → 局域网/WoL」，支持 ARP/Bonjour 扫描、端口探活与设备收藏。")
                        .font(DS.Typography.secondary)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("前往工具箱 →") {
                    appState.requestedToolboxTab = .lanWoL
                    appState.selectedDashboardSection = .toolbox
                }
                .buttonStyle(.aurora)
                .controlSize(.small)
                .fixedSize()
                .dsPointingHand()
            }
        }
    }

    private var categorySubbar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(Category.allCases) { c in
                    DSFilterPill(title: c.rawValue, isSelected: selectedCategory == c) {
                        if DS.Motion.shouldReduceMotion {
                            selectedCategory = c
                        } else {
                            withAnimation(.easeInOut(duration: 0.16)) {
                                selectedCategory = c
                            }
                        }
                    }
                    .focusEffectDisabled()
                }
            }
            .padding(.horizontal, DS.Space.md)
        }
        .frame(height: 40)
    }

    // MARK: - 0. 菜单栏与弹窗定制

    private var istatCustomizationCard: some View {
        settingsSectionCard(
            title: "菜单栏与弹窗外观",
            icon: "paintbrush.pointed",
            subtitle: "自定义菜单栏显示样式、速率单位、主题配色与实时排行展示"
        ) {
            VStack(alignment: .leading, spacing: DS.Space.sm) {
                // 紧凑实时样式预览条（实时响应菜单栏样式、速率单位、图表样式与主题配色）
                SettingsMenuBarLivePreviewStrip(
                    live: appState.live,
                    menuBarMode: appState.settings.menuBarMode,
                    bandwidthUnit: dsBandwidthUnit,
                    chartStyle: appState.settings.chartStyle,
                    rateScope: appState.settings.rateScope,
                    palette: dsPalette
                )

                Divider()

                settingRow(label: "菜单栏显示样式") {
                    DSAuroraDropdownMenu(
                        items: MenuBarDisplayMode.allCases.map { m in
                            DSAuroraMenuItem(
                                id: m.rawValue,
                                title: m.title,
                                isSelected: appState.settings.menuBarMode == m
                            ) {
                                appState.settings.menuBarMode = m
                            }
                        },
                        width: 268,
                        alignTrailing: true
                    ) { isOpen in
                        DSAuroraDropdownTrigger(title: appState.settings.menuBarMode.title, isOpen: isOpen, minWidth: 240)
                    }
                }

                settingRow(label: "速率单位") {
                    DSSegmentedControl(
                        selection: $appState.settings.bandwidthUnit,
                        options: BandwidthUnitFormat.allCases.map { DSSegmentedOption($0, $0.title) }
                    )
                }

                settingRow(label: "实时图表样式") {
                    DSSegmentedControl(
                        selection: $appState.settings.chartStyle,
                        options: PopoverChartStyle.allCases.map { DSSegmentedOption($0, $0.title) }
                    )
                }

                settingRow(label: "主题配色") {
                    HStack(spacing: DS.Space.xs) {
                        paletteChoiceButton(
                            palette: .classicOrangeBlue,
                            upPreview: DS.Colors.previewUpload(for: .classicOrangeBlue),
                            downPreview: DS.Colors.previewDownload(for: .classicOrangeBlue)
                        )
                        paletteChoiceButton(
                            palette: .istatPinkBlue,
                            upPreview: DS.Colors.previewUpload(for: .istatPinkBlue),
                            downPreview: DS.Colors.previewDownload(for: .istatPinkBlue)
                        )
                    }
                }

                settingRow(label: "弹窗应用默认排序") {
                    DSSegmentedControl(
                        selection: $appState.settings.popoverProcessSort,
                        options: PopoverProcessSortMode.allCases.map { DSSegmentedOption($0, $0.title) }
                    )
                }

                settingRow(label: "弹窗应用显示数量") {
                    DSSegmentedControl(
                        selection: $appState.settings.popoverTopCount,
                        options: AppSettingsData.supportedPopoverTopCounts.map { DSSegmentedOption($0, "\($0) 项") },
                        horizontalPadding: 8
                    )
                }

                Divider()

                HStack(spacing: DS.Space.xs) {
                    Text("弹窗延迟检测目标")
                        .font(DS.Typography.body)
                    Spacer()
                    DSSegmentedControl(
                        selection: $appState.settings.pingPreset,
                        options: PingTargetPreset.allCases.map { DSSegmentedOption($0, $0.title) }
                    )

                    if appState.settings.pingPreset == .custom {
                        TextField("如 1.1.1.1 或 223.5.5.5", text: $appState.settings.customPingHost)
                            .textFieldStyle(.roundedBorder)
                            .font(DS.Typography.monoSmall)
                            .frame(width: 148)
                    }
                }
            }
        }
    }

    private func paletteChoiceButton(palette: AccentPalette, upPreview: Color, downPreview: Color) -> some View {
        let selected = appState.settings.accentPalette == palette
        return Button {
            appState.settings.accentPalette = palette
        } label: {
            HStack(spacing: 6) {
                HStack(spacing: 2) {
                    Circle().fill(upPreview).frame(width: 9, height: 9)
                    Circle().fill(downPreview).frame(width: 9, height: 9)
                }
                Text(verbatim: palette.title)
                    .font(.system(size: 11.5, weight: selected ? .semibold : .regular))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(
                selected ? upPreview.opacity(0.14) : DS.Colors.subtleFill(colorScheme),
                in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
                    .strokeBorder(selected ? upPreview.opacity(0.65) : DS.Colors.cardBorder(colorScheme), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .dsPointingHand()
    }

    // MARK: - 1. 通用与全局快捷键设置

    private var generalAndHotKeyCard: some View {
        settingsSectionCard(title: "通用与快捷键", icon: "slider.horizontal.3", subtitle: "开机自启、统计范围、采样频率与全局唤出快捷键") {
            VStack(alignment: .leading, spacing: DS.Space.sm) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("登录时自动启动")
                            .font(DS.Typography.bodyMedium)
                        Text("开机后自动在菜单栏静默运行并持续记录流量")
                            .font(DS.Typography.secondary)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Toggle("", isOn: Binding(
                        get: { launchAtLogin },
                        set: { newVal in
                            LoginItemManager.setEnabled(newVal)
                            launchAtLogin = LoginItemManager.isEnabled
                        }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                }

                if launchAtLogin && LoginItemManager.requiresSystemApproval {
                    HStack(spacing: DS.Space.xs) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 11.5))
                            .foregroundStyle(DS.Colors.statusNotice)
                        Text("需在「系统设置 → 通用 → 登录项与扩展」中允许 NetMeter，登录自启才会生效。")
                            .font(DS.Typography.secondary)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("打开登录项设置") {
                            SMAppService.openSystemSettingsLoginItems()
                        }
                        .buttonStyle(.aurora)
                        .controlSize(.small)
                    }
                    .padding(DS.Space.xs)
                    .background(DS.Colors.statusNotice.opacity(0.10), in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
                }

                Divider()

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("在程序坞 (Dock) 与 ⌘Tab 中显示图标")
                            .font(DS.Typography.bodyMedium)
                        Text("开启后作为完整桌面应用支持 Command+Tab 快速切换与点击程序坞唤起；关闭则仅驻留顶部菜单栏")
                            .font(DS.Typography.secondary)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Toggle("", isOn: $appState.settings.showInDock)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }

                Divider().opacity(0.45)

                settingRow(label: "菜单栏速率统计范围") {
                    DSAuroraDropdownMenu(
                        items: RateScopeMode.allCases.map { s in
                            DSAuroraMenuItem(
                                id: s.rawValue,
                                title: s.title,
                                isSelected: appState.settings.rateScope == s
                            ) {
                                appState.settings.rateScope = s
                            }
                        },
                        width: 248,
                        alignTrailing: true
                    ) { isOpen in
                        DSAuroraDropdownTrigger(title: appState.settings.rateScope.title, isOpen: isOpen, minWidth: 220)
                    }
                }

                settingRow(label: "网速刷新间隔") {
                    DSSegmentedControl(
                        selection: $appState.settings.interfaceSampleSeconds,
                        options: [
                            DSSegmentedOption(1, "1 秒（高刷推荐）"),
                            DSSegmentedOption(2, "2 秒（低功耗）")
                        ]
                    )
                }

                settingRow(label: "应用与连接采样频率") {
                    DSAuroraDropdownMenu(
                        items: FlowRefreshMode.allCases.map { f in
                            DSAuroraMenuItem(
                                id: f.rawValue,
                                title: f.title,
                                isSelected: appState.settings.flowRefreshMode == f
                            ) {
                                appState.settings.flowRefreshMode = f
                            }
                        },
                        width: 248,
                        alignTrailing: true
                    ) { isOpen in
                        DSAuroraDropdownTrigger(title: appState.settings.flowRefreshMode.title, isOpen: isOpen, minWidth: 220)
                    }
                }

                Text(appState.settings.flowRefreshMode.summaryDescription)
                    .font(DS.Typography.secondary)
                    .foregroundStyle(.secondary)

                HStack {
                    Text("自动解析远端 IP 的对应域名")
                        .font(DS.Typography.bodyMedium)
                    Spacer()
                    Toggle("", isOn: $appState.settings.reverseDNSEnabled)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }

                Divider().opacity(0.45)

                // A10 全局热键设置
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("全局快捷键唤出菜单栏弹窗")
                            .font(DS.Typography.bodyMedium)
                        Text("主窗口内支持 ⌘1…⌘0 切换页面、⌘T 打开工具箱、⌘, 打开设置、⌘F 筛选列表、⌘K 唤出命令面板")
                            .font(DS.Typography.secondary)
                            .foregroundStyle(.secondary)
                        if appState.settings.globalHotKeyEnabled && GlobalHotKeyManager.shared.registrationFailed {
                            Text("当前组合键可能与其他应用冲突，建议在右侧菜单更换为其他快捷键预设。")
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(DS.Colors.statusNotice)
                        }
                    }
                    Spacer()
                    if appState.settings.globalHotKeyEnabled {
                        let currentHK = GlobalHotKeyManager.displayString(
                            keyCode: appState.settings.globalHotKeyCode,
                            modifiers: appState.settings.globalHotKeyModifiers
                        )
                        DSAuroraDropdownMenu(
                            items: GlobalHotKeyManager.presets.map { p in
                                DSAuroraMenuItem(
                                    id: p.id,
                                    title: p.label,
                                    isSelected: appState.settings.globalHotKeyCode == p.keyCode && appState.settings.globalHotKeyModifiers == p.modifiers
                                ) {
                                    appState.settings.globalHotKeyCode = p.keyCode
                                    appState.settings.globalHotKeyModifiers = p.modifiers
                                }
                            },
                            width: 160,
                            alignTrailing: true
                        ) { isOpen in
                            DSAuroraDropdownTrigger(title: currentHK, isOpen: isOpen, monospaced: true, minWidth: 120)
                        }
                    }
                    Toggle("", isOn: $appState.settings.globalHotKeyEnabled)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }
            }
        }
    }

    // MARK: - 2. 事件检测 / 空闲检测 / 摘要推送 / 速率告警

    private var detectionAndNotificationsCard: some View {
        settingsSectionCard(title: "提醒与异常检测", icon: "bell.badge.fill", subtitle: "持续高上传记录规则、空闲时段判定、配额提醒与个人热点保护") {
            VStack(alignment: .leading, spacing: DS.Space.sm) {
                HStack(spacing: DS.Space.xs) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("持续高上传事件记录规则")
                            .font(DS.Typography.bodyMedium)
                        Text("公网上传连续高于设定速率满指定时长时，自动记入「事件」时间线")
                            .font(DS.Typography.secondary)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    let mbpsOptions: [(Double, String)] = [
                        (0.5, "≥ 0.5 Mbps"),
                        (1.0, "≥ 1.0 Mbps（默认）"),
                        (2.0, "≥ 2.0 Mbps"),
                        (5.0, "≥ 5.0 Mbps"),
                        (10.0, "≥ 10.0 Mbps")
                    ]
                    let currentMbpsLabel = mbpsOptions.first(where: { abs($0.0 - appState.settings.eventThresholdMbps) < 0.01 })?.1 ?? String(format: "≥ %.1f Mbps", appState.settings.eventThresholdMbps)
                    DSAuroraDropdownMenu(
                        items: mbpsOptions.map { (val, title) in
                            DSAuroraMenuItem(id: "mbps_\(val)", title: title, isSelected: abs(appState.settings.eventThresholdMbps - val) < 0.01) {
                                appState.settings.eventThresholdMbps = val
                            }
                        },
                        width: 168,
                        alignTrailing: true
                    ) { isOpen in
                        DSAuroraDropdownTrigger(title: currentMbpsLabel, isOpen: isOpen, minWidth: 142)
                    }

                    let durOptions: [(Int, String)] = [
                        (10, "持续 ≥ 10 秒"),
                        (30, "持续 ≥ 30 秒"),
                        (60, "持续 ≥ 60 秒（默认）"),
                        (120, "持续 ≥ 120 秒")
                    ]
                    let currentDurLabel = durOptions.first(where: { $0.0 == appState.settings.eventMinDurationSeconds })?.1 ?? "持续 ≥ \(appState.settings.eventMinDurationSeconds) 秒"
                    DSAuroraDropdownMenu(
                        items: durOptions.map { (val, title) in
                            DSAuroraMenuItem(id: "dur_\(val)", title: title, isSelected: appState.settings.eventMinDurationSeconds == val) {
                                appState.settings.eventMinDurationSeconds = val
                            }
                        },
                        width: 176,
                        alignTrailing: true
                    ) { isOpen in
                        DSAuroraDropdownTrigger(title: currentDurLabel, isOpen: isOpen, minWidth: 152)
                    }
                }

                Divider().opacity(0.45)

                settingRow(label: "电脑空闲状态判定时长") {
                    let idleOptions: [(Int, String)] = [
                        (5, "无操作满 5 秒（测试）"),
                        (60, "无操作满 1 分钟"),
                        (300, "无操作满 5 分钟（默认）"),
                        (600, "无操作满 10 分钟"),
                        (900, "无操作满 15 分钟")
                    ]
                    let currentIdleLabel = idleOptions.first(where: { $0.0 == appState.settings.idleThresholdSeconds })?.1 ?? "无操作满 \(appState.settings.idleThresholdSeconds) 秒"
                    DSAuroraDropdownMenu(
                        items: idleOptions.map { (val, title) in
                            DSAuroraMenuItem(id: "idle_\(val)", title: title, isSelected: appState.settings.idleThresholdSeconds == val) {
                                appState.settings.idleThresholdSeconds = val
                            }
                        },
                        width: 224,
                        alignTrailing: true
                    ) { isOpen in
                        DSAuroraDropdownTrigger(title: currentIdleLabel, isOpen: isOpen, minWidth: 204)
                    }
                }

                Divider().opacity(0.45)

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("每日 09:00 发送昨日流量摘要")
                            .font(DS.Typography.bodyMedium)
                        Text("汇总昨日公网上传量、主要耗流应用与高上传事件次数")
                            .font(DS.Typography.secondary)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Toggle("", isOn: $appState.settings.dailySummaryNotificationEnabled)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("每周一 09:00 发送上周流量摘要")
                            .font(DS.Typography.body)
                        Text("汇总近 7 日公网上传与下载总量及主要应用")
                            .font(DS.Typography.secondary)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Toggle("", isOn: $appState.settings.weeklySummaryNotificationEnabled)
                        .toggleStyle(.switch)
                }

                Divider()

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("高上传速率与流量配额提醒")
                            .font(DS.Typography.bodyMedium)
                        Text("同类提醒每 30 分钟最多通知一次，避免频繁打扰")
                            .font(DS.Typography.secondary)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Toggle("", isOn: $appState.settings.alertsEnabled)
                        .toggleStyle(.switch)
                }

                if appState.settings.alertsEnabled {
                    HStack(spacing: 8) {
                        Text("当公网上传超过")
                            .font(DS.Typography.body)
                        TextField("Mbps", value: $appState.settings.uploadAlertThresholdMbps, format: .number)
                            .textFieldStyle(.roundedBorder)
                            .font(DS.Typography.monoSmall)
                            .frame(width: 68)
                        Text("Mbps 持续")
                            .font(DS.Typography.body)
                        Stepper("\(appState.settings.uploadAlertDurationMinutes) 分钟", value: $appState.settings.uploadAlertDurationMinutes, in: 1...60)
                            .font(DS.Typography.monoSmall)
                        Spacer()
                        Toggle("配额达 80% / 100% 时提醒", isOn: $appState.settings.quotaAlertEnabled)
                            .toggleStyle(.switch)
                            .controlSize(.small)
                            .font(DS.Typography.secondary)
                    }
                }

                Divider()

                HStack(spacing: DS.Space.xs) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("个人热点流量保护")
                            .font(DS.Typography.bodyMedium)
                        Text("连接手机热点时单独统计会话用量，发现后台高速耗流应用时提醒并支持快捷退出")
                            .font(DS.Typography.secondary)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if appState.settings.hotspotGuardEnabled {
                        let hotspotOptions: [(Double, String)] = [
                            (100.0, "满 100 MB 提醒"),
                            (200.0, "满 200 MB 提醒"),
                            (500.0, "满 500 MB 提醒"),
                            (1000.0, "满 1 GB 提醒")
                        ]
                        let currentHSLabel = hotspotOptions.first(where: { abs($0.0 - appState.settings.hotspotSessionAlertMB) < 0.1 })?.1 ?? "满 \(Int(appState.settings.hotspotSessionAlertMB)) MB 提醒"
                        DSAuroraDropdownMenu(
                            items: hotspotOptions.map { (val, title) in
                                DSAuroraMenuItem(id: "hs_\(val)", title: title, isSelected: abs(appState.settings.hotspotSessionAlertMB - val) < 0.1) {
                                    appState.settings.hotspotSessionAlertMB = val
                                }
                            },
                            width: 160,
                            alignTrailing: true
                        ) { isOpen in
                            DSAuroraDropdownTrigger(title: currentHSLabel, isOpen: isOpen, minWidth: 138)
                        }
                    }
                    Toggle("", isOn: $appState.settings.hotspotGuardEnabled)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }

                Divider()

                Text("智能场景贴心提醒（均带防抖冷却，避免重复打扰）")
                    .font(DS.Typography.secondary)
                    .foregroundStyle(.secondary)

                smartAlertToggleRow(
                    title: "离开/锁屏期间后台偷跑摘要",
                    subtitle: "离开 ≥ 3 分钟且后台公网消耗 ≥ 100 MB 时，回到电脑后推送汇总",
                    isOn: $appState.settings.alertIdleSummaryEnabled
                )
                smartAlertToggleRow(
                    title: "大文件下载 / 上传完成提醒",
                    subtitle: "持续高速传输（≥ 300 MB 下载或 ≥ 200 MB 上传）结束后通知",
                    isOn: $appState.settings.alertLargeTransferDoneEnabled
                )
                smartAlertToggleRow(
                    title: "AI 出口地区切换提醒",
                    subtitle: "检测到 Claude / ChatGPT 活跃期间代理出口跨国家切换时提醒",
                    isOn: $appState.settings.alertAIRouteDriftEnabled
                )
                smartAlertToggleRow(
                    title: "首次连接新 Wi‑Fi 安全提醒",
                    subtitle: "接入从未记录过的新 Wi‑Fi 时提示当前 TUN / 代理接管状态",
                    isOn: $appState.settings.alertNewPublicWifiEnabled
                )
                smartAlertToggleRow(
                    title: "新应用首次大流量联网提醒",
                    subtitle: "近 7 天无公网记录的应用，上传 ≥ 1 MB/s 或下载 ≥ 5 MB/s 时通知",
                    isOn: $appState.settings.alertNewProcessHeavyTrafficEnabled
                )
                smartAlertToggleRow(
                    title: "断网恢复连通通知",
                    subtitle: "断网持续超过 1 分钟并重新恢复上网时发送通知",
                    isOn: $appState.settings.alertNetworkRecoveryEnabled
                )
            }
        }
    }

    private func smartAlertToggleRow(title: String, subtitle: String, isOn: Binding<Bool>) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(DS.Typography.bodyMedium)
                Text(subtitle)
                    .font(DS.Typography.secondary)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Toggle("", isOn: isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
        }
    }

    // MARK: - 3. 计费周期与配额

    private var billingCard: some View {
        let cycleRange = TimeBucket.billingCycleRange(startDay: appState.settings.billingStartDay)
        return settingsSectionCard(title: "计费周期与配额", icon: "creditcard.fill", subtitle: "与家庭宽带账单周期对齐（十进制 1 GB = 10⁹ 字节，按所选网络位置统计）") {
            VStack(alignment: .leading, spacing: DS.Space.sm) {
                settingRow(label: "概览页周期卡片展示模式") {
                    DSSegmentedControl(
                        selection: $appState.settings.overviewCycleMode,
                        options: OverviewCycleMode.allCases.map { DSSegmentedOption($0, $0.rawValue) }
                    )
                }

                settingRow(label: "计费周期起始日（每月 1–31 日，月底自动对齐）") {
                    HStack(spacing: DS.Space.xs) {
                        let dayLabel = appState.settings.billingStartDay >= 29
                            ? "每月 \(appState.settings.billingStartDay) 日（月末对齐）"
                            : "每月 \(appState.settings.billingStartDay) 日"
                        DSAuroraDropdownMenu(
                            items: (1...31).map { day in
                                DSAuroraMenuItem(
                                    id: "day_\(day)",
                                    title: day >= 29 ? "每月 \(day) 日（月末对齐）" : "每月 \(day) 日",
                                    isSelected: appState.settings.billingStartDay == day
                                ) {
                                    appState.settings.billingStartDay = day
                                }
                            },
                            width: 196,
                            alignTrailing: true
                        ) { isOpen in
                            DSAuroraDropdownTrigger(title: dayLabel, isOpen: isOpen, minWidth: 160)
                        }

                        Text(verbatim: "当前周期: \(Fmt.shortDateFormatter.string(from: cycleRange.start)) – \(Fmt.shortDateFormatter.string(from: cycleRange.end.addingTimeInterval(-1)))")
                            .font(DS.Typography.secondary)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }

                Divider()

                quotaInputRow(label: "月度公网上传配额 (GB)", placeholder: "留空不限制，如 100", text: $monthlyUpQuotaText) {
                    appState.settings.monthlyWanUploadQuotaGB = $0
                }
                quotaInputRow(label: "月度公网下载配额 (GB)", placeholder: "留空不限制，如 1000", text: $monthlyDownQuotaText) {
                    appState.settings.monthlyWanDownloadQuotaGB = $0
                }
                quotaInputRow(label: "每日公网上传预警配额 (GB)", placeholder: "留空不限制，如 10", text: $dailyUpQuotaText) {
                    appState.settings.dailyWanUploadQuotaGB = $0
                }
            }
        }
    }

    private func quotaInputRow(
        label: String,
        placeholder: String,
        text: Binding<String>,
        onCommitValue: @escaping (Double?) -> Void
    ) -> some View {
        let trimmed = text.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let isInvalid = !trimmed.isEmpty && Self.parseValidPositiveGB(trimmed) == nil

        return HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: label)
                    .font(DS.Typography.body)
                if isInvalid {
                    Text("请输入 0 ~ 1,000,000 之间的有效数字（留空表示不限制）")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(DS.Colors.statusAnomaly)
                }
            }
            Spacer()
            HStack(spacing: 6) {
                TextField(placeholder, text: text)
                    .textFieldStyle(.roundedBorder)
                    .font(DS.Typography.monoSmall)
                    .frame(width: 205)
                    .onChange(of: text.wrappedValue) { _, newStr in
                        let t = newStr.trimmingCharacters(in: .whitespacesAndNewlines)
                        if t.isEmpty {
                            onCommitValue(nil)
                        } else if let v = Self.parseValidPositiveGB(t) {
                            onCommitValue(v)
                        }
                    }
                if !text.wrappedValue.isEmpty {
                    Button("清空") {
                        text.wrappedValue = ""
                        onCommitValue(nil)
                    }
                    .font(DS.Typography.secondary)
                }
            }
        }
    }

    // MARK: - 4. A7 按网络位置分开统计管理

    private var locationsCard: some View {
        settingsSectionCard(
            title: "网络环境识别与固定宽带归类",
            icon: "location.fill.viewfinder",
            subtitle: "底层根据「路由器硬件网关 MAC 地址 + iPhone 172.20.10.* 热点网段」精准区分家里、公司与手机热点（无需定位权限也不会混算）"
        ) {
            VStack(alignment: .leading, spacing: DS.Space.xs) {
                HStack(spacing: DS.Space.sm) {
                    Image(systemName: "info.circle")
                        .font(.system(size: 11.5))
                        .foregroundStyle(DS.Colors.download)
                    Text("识别原理：每台路由器都有唯一的硬件 MAC 地址。即使 macOS 默认隐藏了 Wi‑Fi 名称 (SSID)，换到公司或咖啡厅也会按网关 MAC 自动建出新条目；您可直接把常驻路由器改名为「家里」「公司」，或开启定位权限自动读取真实 Wi‑Fi 名。")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    if let locPrefURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocationServices") {
                        Button("定位权限（读取 Wi‑Fi 名）…") {
                            NSWorkspace.shared.open(locPrefURL)
                        }
                        .buttonStyle(.aurora)
                        .controlSize(.mini)
                        .fixedSize()
                    }
                }
                .padding(8)
                .background(DS.Colors.download.opacity(0.07), in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
                if appState.visibleLocations.isEmpty {
                    Text("正在识别当前网络环境…")
                        .font(DS.Typography.secondary)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(appState.visibleLocations) { loc in
                        let isCurrent = appState.activeLocation?.canonicalDisplayName == loc.canonicalDisplayName
                        let mergedCount = appState.knownLocations.filter {
                            !$0.isInternalGapBucket && $0.canonicalDisplayName == loc.canonicalDisplayName
                        }.count
                        let draftTrimmed = (locationDraftNames[loc.locationId] ?? loc.name).trimmingCharacters(in: .whitespacesAndNewlines)
                        let canSaveName = !draftTrimmed.isEmpty && draftTrimmed != loc.name
                        let maskedSSID = Fmt.maskSSID(loc.ssid, masked: appState.settings.maskPublicIPs)
                        let maskedGatewayMAC = Fmt.maskMAC(loc.gatewayMAC, masked: appState.settings.maskPublicIPs)

                        HStack(spacing: DS.Space.sm) {
                            Image(systemName: isCurrent ? "checkmark.circle.fill" : (loc.includeInISP ? "wifi.router" : "personalhotspot"))
                                .foregroundStyle(isCurrent ? DS.Colors.statusNormal : .secondary)

                            TextField("网络名称", text: Binding(
                                get: { locationDraftNames[loc.locationId] ?? loc.name },
                                set: { locationDraftNames[loc.locationId] = $0 }
                            ))
                            .textFieldStyle(.roundedBorder)
                            .font(DS.Typography.bodyMedium)
                            .frame(width: 156)
                            .onSubmit {
                                commitLocationRename(loc, showBanner: true)
                            }

                            Button("保存") {
                                commitLocationRename(loc, showBanner: true)
                            }
                            .buttonStyle(.aurora)
                            .controlSize(.small)
                            .font(DS.Typography.secondary)
                            .fixedSize()
                            .disabled(!canSaveName)

                            VStack(alignment: .leading, spacing: 1) {
                                Text(verbatim: "\(loc.interfaceName)" + (loc.ssid.isEmpty ? "" : " · \(maskedSSID)") + (mergedCount > 1 ? " · 已合并 \(mergedCount) 条记录" : ""))
                                    .font(DS.Typography.monoCaption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                if !loc.gatewayMAC.isEmpty {
                                    Text(verbatim: "网关 \(maskedGatewayMAC)")
                                        .font(DS.Typography.monoCaption)
                                        .foregroundStyle(.tertiary)
                                        .lineLimit(1)
                                }
                            }

                            Spacer(minLength: 4)

                            Toggle("归为固定宽带", isOn: Binding(
                                get: { loc.includeInISP },
                                set: { newInclude in
                                    let validDraft = (locationDraftNames[loc.locationId] ?? loc.name).trimmingCharacters(in: .whitespacesAndNewlines)
                                    let currentName = validDraft.isEmpty ? loc.name : validDraft
                                    let siblings = appState.knownLocations.filter {
                                        !$0.isInternalGapBucket && $0.canonicalDisplayName == loc.canonicalDisplayName
                                    }
                                    let targets = siblings.isEmpty ? [loc] : siblings
                                    for item in targets {
                                        appState.db.updateLocation(locationId: item.locationId, name: currentName, includeInISP: newInclude) {
                                            if item.locationId == targets.last?.locationId {
                                                appState.refreshAggregatedStatsAsync()
                                            }
                                        }
                                    }
                                }
                            ))
                            .toggleStyle(.switch)
                            .controlSize(.small)
                            .font(DS.Typography.secondaryMedium)
                            .fixedSize()
                        }
                        .padding(DS.Space.xs)
                        .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
                    }
                }
            }
        }
    }

    private func commitLocationRename(_ loc: NetworkLocationRecord, showBanner: Bool) {
        let trimmed = (locationDraftNames[loc.locationId] ?? loc.name).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != loc.name else { return }
        let siblings = appState.knownLocations.filter {
            !$0.isInternalGapBucket && $0.canonicalDisplayName == loc.canonicalDisplayName
        }
        let targets = siblings.isEmpty ? [loc] : siblings
        for item in targets {
            appState.db.updateLocation(locationId: item.locationId, name: trimmed, includeInISP: loc.includeInISP) {
                if item.locationId == targets.last?.locationId {
                    appState.refreshAggregatedStatsAsync()
                    if showBanner {
                        statusBanner = StatusBannerState(message: "已更新网络环境名称为「\(trimmed)」。", isError: false)
                    }
                }
            }
        }
    }

    private func commitPendingLocationRenamesSilently() {
        for loc in appState.visibleLocations {
            commitLocationRename(loc, showBanner: false)
        }
    }

    // MARK: - 5. A11 路由器 WAN 出口对账（UPnP SSDP + SOAP 及手动账单对比）

    private var routerReconcileCard: some View {
        let cycleMacWanUp = appState.billingCycleBucket.wanUp
        let manualTrimmed = manualRouterUpGBText.trimmingCharacters(in: .whitespacesAndNewlines)
        let manualInvalid = !manualTrimmed.isEmpty && Self.parseValidPositiveGB(manualTrimmed) == nil

        let manualRouterBytes: UInt64? = {
            guard let manualGB = appState.settings.manualRouterWanUploadGB,
                  manualGB.isFinite, manualGB > 0, manualGB <= 1_000_000 else {
                return nil
            }
            let rawBytes = manualGB * 1_000_000_000.0
            guard rawBytes.isFinite, rawBytes > 0, rawBytes < Double(UInt64.max) else {
                return nil
            }
            return UInt64(rawBytes)
        }()

        let upnpRolloverSuspected: Bool = {
            guard let u = upnpResult, u.totalBytesSent > 0 else { return false }
            return u.mayHave32BitRollover || u.totalBytesSent < cycleMacWanUp
        }()

        // 仅基于用户手动输入的同账期运营商总上传计算全家占比；UPnP 返回的是路由器开机以来的累计字节，与账单周期不同步，不直接用来推断其他设备占比（修复 #28）
        let routerTotalBytes: UInt64? = manualRouterBytes

        return settingsSectionCard(title: "路由器总流量核对", icon: "wifi.router.fill", subtitle: "自动读取支持 UPnP 的路由器外网累计流量，或手动输入宽带账单总量核对本机占比") {
            VStack(alignment: .leading, spacing: DS.Space.sm) {
                HStack(spacing: DS.Space.sm) {
                    Button {
                        isQueryingUPnP = true
                        upnpErrorText = nil
                        UPnPRouterClient.queryRouterWANStatsAsync { res in
                            isQueryingUPnP = false
                            switch res {
                            case .success(let info):
                                upnpResult = info
                            case .failure(let err):
                                upnpErrorText = err.message
                            }
                        }
                    } label: {
                        Label(isQueryingUPnP ? "正在读取路由器数据…" : "读取路由器外网流量", systemImage: "antenna.radiowaves.left.and.right")
                    }
                    .buttonStyle(.auroraProminent)
                    .fixedSize()
                    .disabled(isQueryingUPnP)

                    Spacer()

                    Text("或输入宽带账单总上传 (GB)：")
                        .font(DS.Typography.secondary)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)

                    TextField("例如 85", text: $manualRouterUpGBText)
                        .textFieldStyle(.roundedBorder)
                        .font(DS.Typography.monoSmall)
                        .frame(width: 96)
                        .onChange(of: manualRouterUpGBText) { _, val in
                            let t = val.trimmingCharacters(in: .whitespacesAndNewlines)
                            if t.isEmpty {
                                appState.settings.manualRouterWanUploadGB = nil
                            } else if let valid = Self.parseValidPositiveGB(t) {
                                appState.settings.manualRouterWanUploadGB = valid
                            }
                        }
                }

                if manualInvalid {
                    Text("请输入 0 ~ 1,000,000 之间的有效 GB 数值（留空可清除手动输入）。")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(DS.Colors.statusAnomaly)
                }

                if let info = upnpResult {
                    HStack(spacing: DS.Space.md) {
                        Text(verbatim: "网关：\(info.routerName)")
                            .font(DS.Typography.secondaryMedium)
                        Text(verbatim: "WAN 累计发送：\(Fmt.bytes(info.totalBytesSent))")
                            .font(DS.Typography.monoSmall)
                            .monospacedDigit()
                            .foregroundStyle(DS.Colors.upload)
                        Text(verbatim: "WAN 累计接收：\(Fmt.bytes(info.totalBytesReceived))")
                            .font(DS.Typography.monoSmall)
                            .monospacedDigit()
                            .foregroundStyle(DS.Colors.download)
                    }
                    .padding(DS.Space.xs)
                    .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))

                    if upnpRolloverSuspected {
                        HStack(alignment: .top, spacing: DS.Space.xs) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 11.5))
                                .foregroundStyle(DS.Colors.statusNotice)
                            Text(verbatim: "路由器 UPnP 返回值（\(Fmt.bytes(info.totalBytesSent))）小于本机本周期公网上传（\(Fmt.bytes(cycleMacWanUp))），通常因家用路由器采用 32 位计数器（每满 4.29 GB 自动回绕归零）或中途重启所致。请在上方手动输入运营商账单总上传量以准确核对占比。")
                                .font(DS.Typography.secondary)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(DS.Space.xs)
                        .background(DS.Colors.statusNotice.opacity(0.10), in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
                    } else if manualRouterBytes == nil {
                        HStack(alignment: .top, spacing: DS.Space.xs) {
                            Image(systemName: "info.circle.fill")
                                .font(.system(size: 11.5))
                                .foregroundStyle(.secondary)
                            Text("UPnP 返回的是路由器自上次重启以来的累计字节，通常与运营商计费周期不一致，因此仅作参考；如需核算「本机占全家比例」，请在上方输入运营商同账期总上传量。")
                                .font(DS.Typography.secondary)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(DS.Space.xs)
                        .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
                    }
                } else if let err = upnpErrorText {
                    Text(verbatim: err)
                        .font(DS.Typography.secondary)
                        .foregroundStyle(.secondary)
                }

                if let routerBytes = routerTotalBytes, routerBytes > 0 {
                    if routerBytes < cycleMacWanUp {
                        HStack(spacing: DS.Space.xs) {
                            Image(systemName: "info.circle.fill")
                                .font(.system(size: 11.5))
                                .foregroundStyle(DS.Colors.statusNotice)
                            Text(verbatim: "当前输入的宽带总上传（\(Fmt.bytes(routerBytes))）小于本机本周期公网上传（\(Fmt.bytes(cycleMacWanUp))），请核对账单统计起止日期是否与当前计费周期一致。")
                                .font(DS.Typography.secondary)
                                .foregroundStyle(.secondary)
                        }
                        .padding(DS.Space.xs)
                        .background(DS.Colors.statusNotice.opacity(0.10), in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
                    } else {
                        let sharePct = min(100.0, Double(cycleMacWanUp) / Double(routerBytes) * 100.0)
                        HStack(spacing: DS.Space.sm) {
                            DSStatusBadge(level: sharePct >= 70 ? .notice : .normal, customText: String(format: "本机占全家 %.1f%%", sharePct))
                            Text(verbatim: "本周期本机公网上传 \(Fmt.bytes(cycleMacWanUp)) / 全家宽带总上行 \(Fmt.bytes(routerBytes))；其余 \(String(format: "%.1f%%", max(0, 100 - sharePct))) 来自局域网内其他联网设备。")
                                .font(DS.Typography.secondary)
                                .monospacedDigit()
                                .foregroundStyle(.primary.opacity(0.85))
                        }
                        .padding(DS.Space.xs)
                        .background(DS.Colors.upload.opacity(0.08), in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
                    }
                }
            }
        }
    }

    // MARK: - 6. A12 局域网同网设备发现（ARP + Bonjour，只展示不抓包）

    private var lanDiscoveryCard: some View {
        settingsSectionCard(title: "局域网在线设备", icon: "desktopcomputer.and.arrow.down", subtitle: "扫描当前局域网内的活跃设备（仅读取设备列表，不抓包）；宽带总上传偏高时可辅助排查 NAS、摄像头等设备") {
            VStack(alignment: .leading, spacing: DS.Space.sm) {
                HStack {
                    Text("其他局域网设备的流量不经过本机，若账单总量远高于本机记录，可重点核查以下联网设备。")
                        .font(DS.Typography.secondary)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button {
                        isScanningLAN = true
                        LANScanner.scanAsync(localIP: appState.networkSummary.localIP) { list in
                            lanDevices = list
                            isScanningLAN = false
                            hasScannedLAN = true
                        }
                    } label: {
                        Label(isScanningLAN ? "正在扫描…" : "扫描局域网设备", systemImage: "dot.radiowaves.left.and.right")
                    }
                    .buttonStyle(.aurora)
                    .fixedSize()
                    .disabled(isScanningLAN)
                }

                if hasScannedLAN {
                    if lanDevices.isEmpty {
                        Text("ARP 表中暂未发现其他活跃同网设备。")
                            .font(DS.Typography.secondary)
                            .foregroundStyle(.tertiary)
                    } else {
                        LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 6) {
                            ForEach(lanDevices) { dev in
                                HStack(spacing: DS.Space.xs) {
                                    Image(systemName: dev.isGatewayOrSelfHint == "网关" ? "wifi.router" : (dev.isGatewayOrSelfHint == "本机" ? "laptopcomputer" : "network"))
                                        .font(.system(size: 12))
                                        .foregroundStyle(DS.Colors.lan)
                                        .frame(width: 18)
                                    VStack(alignment: .leading, spacing: 1) {
                                        HStack(spacing: 4) {
                                            Text(verbatim: dev.displayName)
                                                .font(DS.Typography.secondaryMedium)
                                                .lineLimit(1)
                                            if !dev.isGatewayOrSelfHint.isEmpty {
                                                Text(verbatim: dev.isGatewayOrSelfHint)
                                                    .font(.system(size: 8.5, weight: .semibold))
                                                    .foregroundStyle(DS.Colors.download)
                                                    .padding(.horizontal, 4)
                                                    .padding(.vertical, 0.5)
                                                    .background(DS.Colors.download.opacity(0.14), in: Capsule())
                                            }
                                        }
                                        Text(verbatim: "\(Fmt.maskIP(dev.ipAddress, masked: appState.settings.maskPublicIPs)) · \(Fmt.maskMAC(dev.macAddress, masked: appState.settings.maskPublicIPs))")
                                            .font(DS.Typography.monoCaption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                    Spacer(minLength: 0)
                                }
                                .padding(DS.Space.xs)
                                .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - 7. 自定义局域网网段 CIDR

    private var networkCIDRCard: some View {
        settingsSectionCard(title: "局域网网段识别（自定义 CIDR）", icon: "network.badge.shield.half.filled", subtitle: "命中局域网网段的连接计入「局域网流量」，不计入运营商公网流量") {
            VStack(alignment: .leading, spacing: DS.Space.xs) {
                Text("内置私网网段：10.0.0.0/8、172.16.0.0/12、192.168.0.0/16、169.254.0.0/16、127.0.0.0/8、IPv6 fe80::/10、fc00::/7、ff00::/8。")
                    .font(DS.Typography.secondary)
                    .foregroundStyle(.secondary)

                HStack(spacing: DS.Space.xs) {
                    TextField("输入自定义网段（如 100.64.0.0/10 或 fd00::/8）", text: $newCIDRInput)
                        .textFieldStyle(.roundedBorder)
                        .font(DS.Typography.monoSmall)
                        .onSubmit { addCustomCIDR() }

                    Button("添加网段") { addCustomCIDR() }
                        .buttonStyle(.auroraProminent)
                }

                if let err = cidrErrorMessage {
                    Text(verbatim: err)
                        .font(DS.Typography.secondary)
                        .foregroundStyle(DS.Colors.statusAnomaly)
                }

                ForEach(appState.settings.customLANCIDRs, id: \.self) { cidr in
                    HStack {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(DS.Colors.lan)
                            .font(.system(size: 12))
                        Text(verbatim: cidr)
                            .font(DS.Typography.monoSmall)
                        Spacer()
                        Button(role: .destructive) {
                            appState.settings.customLANCIDRs.removeAll { $0 == cidr }
                        } label: {
                            Label("移除", systemImage: "trash")
                                .font(DS.Typography.secondary)
                        }
                        .buttonStyle(.borderless)
                    }
                    .padding(.horizontal, DS.Space.xs)
                    .padding(.vertical, 5)
                    .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
                }
            }
        }
    }

    private func addCustomCIDR() {
        guard let rule = CIDRRule.parse(newCIDRInput) else {
            cidrErrorMessage = "CIDR 格式无效，请输入如 192.168.50.0/24、100.64.0.0/10 或 fd00::/8"
            return
        }
        cidrErrorMessage = nil
        if !appState.settings.customLANCIDRs.contains(rule.raw) {
            appState.settings.customLANCIDRs.append(rule.raw)
        }
        newCIDRInput = ""
    }

    // MARK: - 8. A6 对账报告与 CSV/JSON 数据管理

    private var dataAndReportCard: some View {
        settingsSectionCard(title: "流量统计报告与数据存储", icon: "externaldrive.fill.badge.checkmark", subtitle: "支持生成标准 A4 PDF 流量报告及导出带 UTF-8 BOM 的 Excel/Numbers CSV 与 JSON") {
            VStack(alignment: .leading, spacing: DS.Space.sm) {
                HStack(spacing: DS.Space.xs) {
                    Button {
                        appState.selectedDashboardSection = .report
                    } label: {
                        Label("生成报告 (A4 PDF)…", systemImage: "doc.richtext")
                    }
                    .buttonStyle(.auroraProminent)
                    .dsPointingHand()

                    Button {
                        TrafficExporter.saveWithPanelAsync(format: .dailySummaryCSV, appState: appState) { outcome in
                            switch outcome {
                            case .saved(let url):
                                lastExportedURL = url
                                statusBanner = StatusBannerState(message: "已导出按日汇总 CSV：\(url.lastPathComponent)", isError: false)
                            case .failed(let err):
                                lastExportedURL = nil
                                statusBanner = StatusBannerState(message: "导出按日汇总 CSV 失败：\(err)", isError: true)
                            case .cancelled:
                                break
                            }
                        }
                    } label: {
                        Label("导出按日汇总 CSV…", systemImage: "tablecells")
                    }

                    Button {
                        TrafficExporter.saveWithPanelAsync(format: .appDailyDetailCSV, appState: appState) { outcome in
                            switch outcome {
                            case .saved(let url):
                                lastExportedURL = url
                                statusBanner = StatusBannerState(message: "已导出应用按日明细 CSV：\(url.lastPathComponent)", isError: false)
                            case .failed(let err):
                                lastExportedURL = nil
                                statusBanner = StatusBannerState(message: "导出应用明细 CSV 失败：\(err)", isError: true)
                            case .cancelled:
                                break
                            }
                        }
                    } label: {
                        Label("导出应用明细 CSV…", systemImage: "list.bullet.rectangle")
                    }

                    Button {
                        TrafficExporter.saveWithPanelAsync(format: .fullJSON, appState: appState) { outcome in
                            switch outcome {
                            case .saved(let url):
                                lastExportedURL = url
                                statusBanner = StatusBannerState(message: "已导出完整 JSON：\(url.lastPathComponent)", isError: false)
                            case .failed(let err):
                                lastExportedURL = nil
                                statusBanner = StatusBannerState(message: "导出 JSON 失败：\(err)", isError: true)
                            case .cancelled:
                                break
                            }
                        }
                    } label: {
                        Label("导出 JSON…", systemImage: "curlybraces")
                    }
                }

                Divider()

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("本地 SQLite 数据库路径")
                            .font(DS.Typography.bodyMedium)
                        Text(verbatim: Database.supportDir.path)
                            .font(DS.Typography.monoCaption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("打开数据目录") {
                        appState.collector.flushPendingAsync {
                            NSWorkspace.shared.activateFileViewerSelecting([Database.dbURL])
                        }
                    }
                    .buttonStyle(.aurora)
                    .controlSize(.small)
                }

                Divider().opacity(0.5)

                // 独立危险操作区域
                HStack(spacing: DS.Space.sm) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(DS.Colors.statusAnomaly)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("危险区域 · 清除所有历史流量数据")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(DS.Colors.statusAnomaly)
                        Text("永久清空分钟级、小时级、应用、去向及事件记录（保留网络位置与自定义网段），此操作不可恢复。")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(role: .destructive) {
                        showResetConfirm = true
                    } label: {
                        Label("清除所有数据…", systemImage: "trash")
                            .foregroundStyle(DS.Colors.statusAnomaly)
                    }
                    .buttonStyle(.aurora)
                    .controlSize(.small)
                    .fixedSize()
                }
                .padding(10)
                .background(DS.Colors.statusAnomaly.opacity(0.08), in: RoundedRectangle(cornerRadius: DS.Radius.control + 1, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: DS.Radius.control + 1, style: .continuous)
                        .strokeBorder(DS.Colors.statusAnomaly.opacity(0.30), lineWidth: 0.85)
                )
            }
        }
    }

    // MARK: - 9. 关于与三口径说明

    private var aboutCard: some View {
        let sortedIfaces = appState.cumulative64.keys.sorted()
        return settingsSectionCard(title: "关于 NetMeter 与统计口径", icon: "info.circle.fill", subtitle: "版本 3.5.0 · 原生轻量、数据仅存于本机的全能流量监控与 AI 网络护航工具") {
            VStack(alignment: .leading, spacing: DS.Space.xs) {
                Text("• 公网流量：访问外部互联网的真实连接流量合计；经本地代理（Clash / Mihomo / Surge 等）中转的应用流量按活跃比例归因展示，不重复计入总计。")
                    .font(DS.Typography.secondary)
                    .foregroundStyle(.secondary)
                Text("• 局域网流量：私有网段、链路本地及自定义网段内的传输（如 NAS 文件共享、屏幕共享、隔空投送），仅在内网流转，不计入宽带账单。")
                    .font(DS.Typography.secondary)
                    .foregroundStyle(.secondary)
                Text("• 系统与未归类：物理接口总流量减去公网与局域网流量，包含应用未运行期间补算的接口差额、局域网高速下载回传的确认包及底层网络协议头开销。")
                    .font(DS.Typography.secondary)
                    .foregroundStyle(.secondary)

                if !sortedIfaces.isEmpty {
                    Divider().padding(.vertical, 2)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: DS.Space.xs) {
                            ForEach(sortedIfaces.filter {
                                let st = appState.cumulative64[$0]
                                return (st?.ibytes ?? 0) > 0 || (st?.obytes ?? 0) > 0
                            }, id: \.self) { name in
                                if let st = appState.cumulative64[name] {
                                    Text(verbatim: "\(name): ↑ \(Fmt.bytes(st.obytes)) / ↓ \(Fmt.bytes(st.ibytes))")
                                        .font(DS.Typography.monoCaption)
                                        .lineLimit(1)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 4)
                                        .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                                        .fixedSize()
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - Helpers

    private func syncLocationDrafts() {
        for loc in appState.knownLocations where locationDraftNames[loc.locationId] == nil {
            locationDraftNames[loc.locationId] = loc.name
        }
    }

    private func syncTextFromSettings() {
        func fmtOpt(_ val: Double?) -> String {
            guard let v = val else { return "" }
            return v.truncatingRemainder(dividingBy: 1) == 0 ? String(Int(v)) : String(v)
        }
        monthlyUpQuotaText = fmtOpt(appState.settings.monthlyWanUploadQuotaGB)
        monthlyDownQuotaText = fmtOpt(appState.settings.monthlyWanDownloadQuotaGB)
        dailyUpQuotaText = fmtOpt(appState.settings.dailyWanUploadQuotaGB)
        manualRouterUpGBText = fmtOpt(appState.settings.manualRouterWanUploadGB)
    }

    private func settingRow<Content: View>(label: String, @ViewBuilder control: () -> Content) -> some View {
        HStack {
            Text(verbatim: label)
                .font(DS.Typography.body)
            Spacer()
            control()
        }
    }

    private func settingsSectionCard<Content: View>(
        title: String,
        icon: String,
        subtitle: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        DSCard(padding: DS.Space.md) {
            VStack(alignment: .leading, spacing: DS.Space.sm) {
                HStack(spacing: DS.Space.xs) {
                    Image(systemName: icon)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(DS.Colors.download)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(verbatim: title)
                            .font(DS.Typography.sectionTitle)
                        Text(verbatim: subtitle)
                            .font(DS.Typography.secondary)
                            .foregroundStyle(.secondary)
                    }
                }
                Divider()
                content()
            }
        }
    }
}

/// 独立菜单栏与图表实时样式预览条（隔离高频 LiveRateState 订阅，实时反映样式、单位、曲线与双主题切换）
private struct SettingsMenuBarLivePreviewStrip: View {
    @ObservedObject var live: LiveRateState
    let menuBarMode: MenuBarDisplayMode
    let bandwidthUnit: BandwidthUnitFormat
    let chartStyle: PopoverChartStyle
    let rateScope: RateScopeMode
    let palette: AccentPalette

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let upColor = DS.Colors.previewUpload(for: palette)
        let downColor = DS.Colors.previewDownload(for: palette)
        let liveUp = rateScope == .wanOnly ? live.wanUpRate : live.totalUpRate
        let liveDown = rateScope == .wanOnly ? live.wanDownRate : live.totalDownRate
        let hasLiveTraffic = (liveUp + liveDown) >= 50
        let previewUp = hasLiveTraffic ? liveUp : 1_450_000.0
        let previewDown = hasLiveTraffic ? liveDown : 8_620_000.0
        let previewWanUp = live.wanUpRate >= 50 ? live.wanUpRate : 1_450_000.0

        HStack(spacing: DS.Space.md) {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: "菜单栏实时预览 · \(menuBarMode.title)")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                HStack(spacing: 6) {
                    switch menuBarMode {
                    case .iconOnly:
                        Image(systemName: "arrow.up.arrow.down.circle")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(.primary)
                    case .wanUploadOnly:
                        HStack(spacing: 2.5) {
                            Text("↑")
                                .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                                .foregroundStyle(upColor)
                            Text(verbatim: Fmt.menuRate(previewWanUp, unit: bandwidthUnit))
                                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                                .monospacedDigit()
                        }
                    case .dualLine:
                        dualRateColumn(up: previewUp, down: previewDown, upColor: upColor, downColor: downColor)
                    case .graphAndDualLine:
                        mirroredBarsPreview(barCount: 10, height: 16, upColor: upColor, downColor: downColor)
                            .frame(width: 28, height: 16)
                        dualRateColumn(up: previewUp, down: previewDown, upColor: upColor, downColor: downColor)
                    }
                }
                .padding(.horizontal, 10)
                .frame(height: 28)
                .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(DS.Colors.cardBorder(colorScheme), lineWidth: 0.8)
                )
            }

            Divider().frame(height: 40)

            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: "图表与配色预览 · \(palette.title)")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                HStack(spacing: 10) {
                    if chartStyle == .centeredBars {
                        mirroredBarsPreview(barCount: 18, height: 22, upColor: upColor, downColor: downColor)
                            .frame(width: 76, height: 22)
                    } else {
                        smoothAreaPreview(upColor: upColor, downColor: downColor)
                            .frame(width: 76, height: 22)
                    }

                    HStack(spacing: 8) {
                        HStack(spacing: 4) {
                            Circle().fill(upColor).frame(width: 7, height: 7)
                            Text("上传")
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(upColor)
                        }
                        HStack(spacing: 4) {
                            Circle().fill(downColor).frame(width: 7, height: 7)
                            Text("下载")
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(downColor)
                        }
                    }
                }
                .padding(.horizontal, 10)
                .frame(height: 28)
                .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(DS.Colors.cardBorder(colorScheme), lineWidth: 0.8)
                )
            }

            Spacer(minLength: 0)
        }
        .padding(DS.Space.xs + 2)
        .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
    }

    private func dualRateColumn(up: Double, down: Double, upColor: Color, downColor: Color) -> some View {
        VStack(alignment: .trailing, spacing: 0) {
            HStack(spacing: 2) {
                Text("↑")
                    .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(upColor)
                Text(verbatim: Fmt.menuRate(up, unit: bandwidthUnit))
                    .font(.system(size: 9, weight: .medium, design: .monospaced))
                    .monospacedDigit()
            }
            HStack(spacing: 2) {
                Text("↓")
                    .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(downColor)
                Text(verbatim: Fmt.menuRate(down, unit: bandwidthUnit))
                    .font(.system(size: 9, weight: .medium, design: .monospaced))
                    .monospacedDigit()
            }
        }
    }

    private func mirroredBarsPreview(barCount: Int, height: CGFloat, upColor: Color, downColor: Color) -> some View {
        let sampleUp: [CGFloat] = [0.2, 0.45, 0.3, 0.8, 0.95, 0.55, 0.35, 0.7, 0.5, 0.85, 0.4, 0.6, 0.9, 0.5, 0.3, 0.65, 0.75, 0.45]
        let sampleDown: [CGFloat] = [0.35, 0.6, 0.85, 0.5, 0.4, 0.9, 0.75, 0.45, 0.65, 0.55, 0.8, 0.4, 0.5, 0.7, 0.6, 0.85, 0.5, 0.7]
        let halfH = max(4, (height - 2) / 2.0)

        return HStack(spacing: 1.2) {
            ForEach(0..<barCount, id: \.self) { i in
                let u = sampleUp[i % sampleUp.count] * halfH
                let d = sampleDown[i % sampleDown.count] * halfH
                VStack(spacing: 0.8) {
                    Spacer(minLength: 0)
                    RoundedRectangle(cornerRadius: 0.8)
                        .fill(upColor)
                        .frame(width: 2.2, height: max(1.5, u))
                    RoundedRectangle(cornerRadius: 0.8)
                        .fill(downColor)
                        .frame(width: 2.2, height: max(1.5, d))
                    Spacer(minLength: 0)
                }
                .frame(height: height)
            }
        }
    }

    private func smoothAreaPreview(upColor: Color, downColor: Color) -> some View {
        Canvas { ctx, size in
            let downPts: [CGFloat] = [0.25, 0.45, 0.75, 0.52, 0.88, 0.64, 0.80]
            let upPts: [CGFloat] = [0.15, 0.32, 0.24, 0.60, 0.42, 0.50, 0.36]

            func strokeAndFill(_ norms: [CGFloat], color: Color) {
                guard norms.count > 1 else { return }
                let stepX = size.width / CGFloat(norms.count - 1)
                var line = Path()
                for (idx, val) in norms.enumerated() {
                    let pt = CGPoint(x: CGFloat(idx) * stepX, y: size.height * (1.0 - val * 0.85))
                    if idx == 0 { line.move(to: pt) } else { line.addLine(to: pt) }
                }
                var area = line
                area.addLine(to: CGPoint(x: size.width, y: size.height))
                area.addLine(to: CGPoint(x: 0, y: size.height))
                area.closeSubpath()
                ctx.fill(area, with: .linearGradient(
                    Gradient(colors: [color.opacity(0.32), color.opacity(0.02)]),
                    startPoint: .zero,
                    endPoint: CGPoint(x: 0, y: size.height)
                ))
                ctx.stroke(line, with: .color(color), lineWidth: 1.4)
            }

            strokeAndFill(downPts, color: downColor)
            strokeAndFill(upPts, color: upColor)
        }
    }
}
