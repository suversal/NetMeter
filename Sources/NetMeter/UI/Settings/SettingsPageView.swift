import AppKit
import SwiftUI

/// v3 系统设置与管理页面（100% 采用 DS.* 设计系统 Token，涵盖通用/A10全局热键、A2/A3/A9检测与通知、计费配额、A7网络位置/A11路由器UPnP对账/A12局域网设备发现、A6报告与数据导出、三口径说明）
struct SettingsPageView: View {
    @ObservedObject var appState: AppState
    @Environment(\.colorScheme) private var colorScheme

    enum Category: String, CaseIterable, Identifiable {
        case all = "全部"
        case general = "通用与快捷键"
        case detection = "检测与通知"
        case billing = "计费配额"
        case network = "位置与局域网"
        case data = "报告与数据"
        case about = "关于"
        var id: String { rawValue }
    }

    @State private var selectedCategory: Category = .all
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
    @State private var statusBannerMessage: String? = nil
    @State private var showResetConfirm: Bool = false

    var body: some View {
        VStack(spacing: 0) {
            categorySubbar
            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: DS.Space.md) {
                    if let banner = statusBannerMessage {
                        HStack(spacing: DS.Space.xs) {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(DS.Colors.statusNormal)
                            Text(verbatim: banner)
                                .font(DS.Typography.secondaryMedium)
                            Spacer()
                            if let url = lastExportedURL {
                                Button("在访达中显示") {
                                    NSWorkspace.shared.activateFileViewerSelecting([url])
                                }
                                .font(DS.Typography.secondaryMedium)
                            }
                            Button {
                                statusBannerMessage = nil
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 10))
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(DS.Space.sm)
                        .background(DS.Colors.statusNormal.opacity(0.12), in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
                    }

                    if shouldShow(.general) {
                        istatCustomizationCard
                        generalAndHotKeyCard
                    }
                    if shouldShow(.detection) { detectionAndNotificationsCard }
                    if shouldShow(.billing) { billingCard }
                    if shouldShow(.network) {
                        locationsCard
                        routerReconcileCard
                        lanDiscoveryCard
                        networkCIDRCard
                    }
                    if shouldShow(.data) { dataAndReportCard }
                    if shouldShow(.about) { aboutCard }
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
        .alert("确认清除所有历史流量数据？", isPresented: $showResetConfirm) {
            Button("取消", role: .cancel) {}
            Button("确认清除", role: .destructive) {
                appState.collector.resetAllDataAsync {
                    appState.refreshAggregatedStatsAsync()
                    statusBannerMessage = "已清空所有统计数据，从当前时刻重新开始累计。"
                    lastExportedURL = nil
                }
            }
        } message: {
            Text("此操作将永久删除分钟级、小时级、应用、去向及突发事件历史记录（不会删除网络位置与自定义网段），操作不可恢复。")
        }
    }

    private func shouldShow(_ cat: Category) -> Bool {
        selectedCategory == .all || selectedCategory == cat
    }

    private var categorySubbar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(Category.allCases) { c in
                    let sel = selectedCategory == c
                    Button {
                        selectedCategory = c
                    } label: {
                        Text(verbatim: c.rawValue)
                            .font(.system(size: 12, weight: sel ? .semibold : .regular))
                            .foregroundStyle(sel ? DS.Colors.download : Color.primary.opacity(0.8))
                            .padding(.horizontal, 11)
                            .padding(.vertical, 5)
                            .background(
                                sel ? DS.Colors.download.opacity(0.15) : DS.Colors.subtleFill(colorScheme),
                                in: Capsule()
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, DS.Space.md)
            .padding(.vertical, DS.Space.xs + 2)
        }
    }

    // MARK: - 0. v3.5 菜单栏与弹窗视觉定制（iStat 风格实时预览）

    private var istatCustomizationCard: some View {
        settingsSectionCard(
            title: "菜单栏与弹窗定制",
            icon: "paintbrush.pointed",
            subtitle: "iStat 风格微缩镜像频谱、全局带宽单位、主题高对比配色与实时诊断偏好"
        ) {
            VStack(alignment: .leading, spacing: DS.Space.sm) {
                // 紧凑实时样式预览条
                HStack(spacing: DS.Space.md) {
                    // 模拟菜单栏预览胶囊
                    VStack(alignment: .leading, spacing: 4) {
                        Text("菜单栏实时预览")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)

                        HStack(spacing: 6) {
                            if appState.settings.menuBarMode == .iconOnly {
                                Image(systemName: "arrow.up.arrow.down.circle")
                                    .font(.system(size: 14, weight: .medium))
                            } else if appState.settings.menuBarMode == .wanUploadOnly {
                                Text(verbatim: "↑ \(Fmt.menuRate(1_450_000, unit: appState.settings.bandwidthUnit))")
                                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                                    .monospacedDigit()
                            } else {
                                if appState.settings.menuBarMode == .graphAndDualLine {
                                    miniPreviewMirroredBars(barCount: 10, height: 16)
                                        .frame(width: 24, height: 16)
                                }
                                VStack(alignment: .trailing, spacing: 0) {
                                    Text(verbatim: "↑ \(Fmt.menuRate(1_450_000, unit: appState.settings.bandwidthUnit))")
                                        .font(.system(size: 9, weight: .medium, design: .monospaced))
                                        .monospacedDigit()
                                    Text(verbatim: "↓ \(Fmt.menuRate(8_620_000, unit: appState.settings.bandwidthUnit))")
                                        .font(.system(size: 9, weight: .medium, design: .monospaced))
                                        .monospacedDigit()
                                }
                            }
                        }
                        .padding(.horizontal, 10)
                        .frame(height: 28)
                        .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    }

                    Divider().frame(height: 40)

                    // 模拟图表与主题色预览
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: "图表与配色预览 · \(appState.settings.accentPalette.title)")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)

                        HStack(spacing: 10) {
                            if appState.settings.chartStyle == .centeredBars {
                                miniPreviewMirroredBars(barCount: 18, height: 22)
                                    .frame(width: 76, height: 22)
                            } else {
                                HStack(spacing: 4) {
                                    Capsule().fill(DS.Colors.uploadGradient).frame(width: 34, height: 6)
                                    Capsule().fill(DS.Colors.downloadGradient).frame(width: 34, height: 6)
                                }
                                .frame(width: 76, height: 22)
                            }

                            HStack(spacing: 8) {
                                HStack(spacing: 4) {
                                    Circle().fill(DS.Colors.upload).frame(width: 7, height: 7)
                                    Text("上传")
                                        .font(.system(size: 10.5, weight: .medium))
                                        .foregroundStyle(DS.Colors.upload)
                                }
                                HStack(spacing: 4) {
                                    Circle().fill(DS.Colors.download).frame(width: 7, height: 7)
                                    Text("下载")
                                        .font(.system(size: 10.5, weight: .medium))
                                        .foregroundStyle(DS.Colors.download)
                                }
                            }
                        }
                        .padding(.horizontal, 10)
                        .frame(height: 28)
                        .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    }

                    Spacer(minLength: 0)
                }
                .padding(DS.Space.xs + 2)
                .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))

                Divider()

                settingRow(label: "菜单栏显示模式") {
                    Picker("", selection: $appState.settings.menuBarMode) {
                        ForEach(MenuBarDisplayMode.allCases) { m in
                            Text(m.title).tag(m)
                        }
                    }
                    .frame(width: 280)
                }

                settingRow(label: "全局带宽速率单位") {
                    Picker("", selection: $appState.settings.bandwidthUnit) {
                        ForEach(BandwidthUnitFormat.allCases) { u in
                            Text(u.title).tag(u)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 280)
                }

                settingRow(label: "实时速率图表样式") {
                    Picker("", selection: $appState.settings.chartStyle) {
                        ForEach(PopoverChartStyle.allCases) { s in
                            Text(s.title).tag(s)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 280)
                }

                settingRow(label: "主题配色方案") {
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

                settingRow(label: "弹窗进程默认排序") {
                    Picker("", selection: $appState.settings.popoverProcessSort) {
                        ForEach(PopoverProcessSortMode.allCases) { m in
                            Text(m.title).tag(m)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 280)
                }

                settingRow(label: "弹窗 Top 排行数量") {
                    Picker("", selection: $appState.settings.popoverTopCount) {
                        ForEach(AppSettingsData.supportedPopoverTopCounts, id: \.self) { count in
                            Text("\(count) 个").tag(count)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 280)
                }

                Divider()

                HStack(spacing: DS.Space.xs) {
                    Text("弹窗实时 PING 目标")
                        .font(DS.Typography.body)
                    Spacer()
                    Picker("", selection: $appState.settings.pingPreset) {
                        ForEach(PingTargetPreset.allCases) { p in
                            Text(p.title).tag(p)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 180)

                    if appState.settings.pingPreset == .custom {
                        TextField("如 1.1.1.1 或 8.8.8.8", text: $appState.settings.customPingHost)
                            .textFieldStyle(.roundedBorder)
                            .font(DS.Typography.monoSmall)
                            .frame(width: 140)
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
    }

    private func miniPreviewMirroredBars(barCount: Int, height: CGFloat) -> some View {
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
                        .fill(DS.Colors.upload)
                        .frame(width: 2.2, height: max(1.5, u))
                    RoundedRectangle(cornerRadius: 0.8)
                        .fill(DS.Colors.download)
                        .frame(width: 2.2, height: max(1.5, d))
                    Spacer(minLength: 0)
                }
                .frame(height: height)
            }
        }
    }

    // MARK: - 1. 通用与 A10 全局快捷键设置

    private var generalAndHotKeyCard: some View {
        settingsSectionCard(title: "通用与全局快捷键", icon: "slider.horizontal.3", subtitle: "自启动、菜单栏显示、采样频率与 Carbon 全局 Popover 热键") {
            VStack(alignment: .leading, spacing: DS.Space.sm) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("登录 macOS 时自动启动")
                            .font(DS.Typography.bodyMedium)
                        Text("优先注册系统登录项，受限时自动配置用户 LaunchAgent")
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
                    .toggleStyle(.switch)
                }

                Divider()

                settingRow(label: "菜单栏显示模式") {
                    Picker("", selection: $appState.settings.menuBarMode) {
                        ForEach(MenuBarDisplayMode.allCases) { m in
                            Text(m.title).tag(m)
                        }
                    }
                    .frame(width: 260)
                }

                settingRow(label: "菜单栏默认速率口径") {
                    Picker("", selection: $appState.settings.rateScope) {
                        ForEach(RateScopeMode.allCases) { s in
                            Text(s.title).tag(s)
                        }
                    }
                    .frame(width: 260)
                }

                settingRow(label: "物理网卡采样间隔") {
                    Picker("", selection: $appState.settings.interfaceSampleSeconds) {
                        Text("每 1 秒（极速响应）").tag(1)
                        Text("每 2 秒（标准推荐，防 32 位回绕）").tag(2)
                    }
                    .frame(width: 260)
                }

                settingRow(label: "应用与连接采样频率") {
                    Picker("", selection: $appState.settings.flowRefreshMode) {
                        ForEach(FlowRefreshMode.allCases) { f in
                            Text(f.title).tag(f)
                        }
                    }
                    .frame(width: 260)
                }

                HStack {
                    Text("实时连接与去向启用异步反向 DNS 解析")
                        .font(DS.Typography.body)
                    Spacer()
                    Toggle("", isOn: $appState.settings.reverseDNSEnabled)
                        .toggleStyle(.switch)
                }

                Divider()

                // A10 全局热键设置
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("全局快捷键呼出菜单栏 Popover")
                            .font(DS.Typography.bodyMedium)
                        Text("主窗口内同时支持 ⌘1…⌘7 切换页面、⌘F 搜索过滤、⌘K 打开命令面板")
                            .font(DS.Typography.secondary)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if appState.settings.globalHotKeyEnabled {
                        Menu {
                            ForEach(GlobalHotKeyManager.presets) { p in
                                Button(p.label) {
                                    appState.settings.globalHotKeyCode = p.keyCode
                                    appState.settings.globalHotKeyModifiers = p.modifiers
                                }
                            }
                        } label: {
                            Text(verbatim: GlobalHotKeyManager.displayString(
                                keyCode: appState.settings.globalHotKeyCode,
                                modifiers: appState.settings.globalHotKeyModifiers
                            ))
                            .font(DS.Typography.monoSmall)
                        }
                        .frame(width: 128)
                    }
                    Toggle("", isOn: $appState.settings.globalHotKeyEnabled)
                        .toggleStyle(.switch)
                }
            }
        }
    }

    // MARK: - 2. A2 事件检测 / A3 空闲检测（含快速验证调试阈值）/ A9 摘要推送 / 速率告警

    private var detectionAndNotificationsCard: some View {
        settingsSectionCard(title: "智能检测与摘要通知", icon: "bell.badge.fill", subtitle: "上传突发事件归档阈值、无人值守空闲判定、异常告警及每日/每周摘要") {
            VStack(alignment: .leading, spacing: DS.Space.sm) {
                // A2 上传突发事件阈值
                HStack(spacing: DS.Space.xs) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("上传突发事件记录规则（事件页自动归档）")
                            .font(DS.Typography.bodyMedium)
                        Text("公网上传连续高于设定速率满最短时长即合并记为一次突发事件（保留 400 天）")
                            .font(DS.Typography.secondary)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Picker("速率", selection: $appState.settings.eventThresholdMbps) {
                        Text("≥ 0.5 Mbps").tag(0.5)
                        Text("≥ 1.0 Mbps (默认)").tag(1.0)
                        Text("≥ 2.0 Mbps").tag(2.0)
                        Text("≥ 5.0 Mbps").tag(5.0)
                        Text("≥ 10.0 Mbps").tag(10.0)
                    }
                    .labelsHidden()
                    .frame(width: 156)

                    Picker("时长", selection: $appState.settings.eventMinDurationSeconds) {
                        Text("持续 ≥ 10 秒（快速验证）").tag(10)
                        Text("持续 ≥ 30 秒").tag(30)
                        Text("持续 ≥ 60 秒（默认）").tag(60)
                        Text("持续 ≥ 120 秒").tag(120)
                    }
                    .labelsHidden()
                    .frame(width: 175)
                }

                Divider()

                // A3 无人值守检测阈值（含 5 秒调试开关以便快速验证）
                settingRow(label: "无人值守（空闲时上传）判定阈值") {
                    Picker("", selection: $appState.settings.idleThresholdSeconds) {
                        Text("无操作 > 5 秒（调试快速验证）").tag(5)
                        Text("无操作 > 60 秒（1 分钟）").tag(60)
                        Text("无操作 > 300 秒（5 分钟 · 默认）").tag(300)
                        Text("无操作 > 600 秒（10 分钟）").tag(600)
                        Text("无操作 > 900 秒（15 分钟）").tag(900)
                    }
                    .frame(width: 260)
                }

                Divider()

                // A9 每日/每周摘要通知
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("每天早上 09:00 推送昨日上行摘要")
                            .font(DS.Typography.body)
                        Text("汇总昨日公网总上传、头号应用及突发事件次数")
                            .font(DS.Typography.secondary)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Toggle("", isOn: $appState.settings.dailySummaryNotificationEnabled)
                        .toggleStyle(.switch)
                }

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("每周一早上 09:00 推送上周流量周报")
                            .font(DS.Typography.body)
                        Text("汇总过去 7 天公网总上/下行与头号来源")
                            .font(DS.Typography.secondary)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Toggle("", isOn: $appState.settings.weeklySummaryNotificationEnabled)
                        .toggleStyle(.switch)
                }

                Divider()

                // 原有持续超速与配额预警
                HStack {
                    Text("启用异常高上传速率与配额系统告警（30 分钟去抖）")
                        .font(DS.Typography.bodyMedium)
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
                        Toggle("配额 80%/100% 通知", isOn: $appState.settings.quotaAlertEnabled)
                            .toggleStyle(.switch)
                            .controlSize(.small)
                            .font(DS.Typography.secondary)
                    }
                }
            }
        }
    }

    // MARK: - 3. 计费周期与配额

    private var billingCard: some View {
        let cycleRange = TimeBucket.billingCycleRange(startDay: appState.settings.billingStartDay)
        return settingsSectionCard(title: "计费周期与配额", icon: "creditcard.fill", subtitle: "与家庭宽带账单周期对齐（十进制 1 GB = 10⁹ 字节，按所选网络位置统计）") {
            VStack(alignment: .leading, spacing: DS.Space.sm) {
                settingRow(label: "计费周期起始日（每月 1–28 日）") {
                    HStack(spacing: DS.Space.xs) {
                        Picker("", selection: $appState.settings.billingStartDay) {
                            ForEach(1...28, id: \.self) { day in
                                Text("每月 \(day) 日").tag(day)
                            }
                        }
                        .frame(width: 135)

                        Text(verbatim: "当前周期: \(Fmt.shortDateFormatter.string(from: cycleRange.start)) – \(Fmt.shortDateFormatter.string(from: cycleRange.end.addingTimeInterval(-1)))")
                            .font(DS.Typography.secondary)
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
        HStack {
            Text(verbatim: label)
                .font(DS.Typography.body)
            Spacer()
            HStack(spacing: 6) {
                TextField(placeholder, text: text)
                    .textFieldStyle(.roundedBorder)
                    .font(DS.Typography.monoSmall)
                    .frame(width: 205)
                    .onChange(of: text.wrappedValue) { _, newStr in
                        let trimmed = newStr.trimmingCharacters(in: .whitespacesAndNewlines)
                        if trimmed.isEmpty {
                            onCommitValue(nil)
                        } else if let v = Double(trimmed), v > 0 {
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
        settingsSectionCard(title: "网络位置识别与对账归属", icon: "location.fill.viewfinder", subtitle: "通过默认网关 MAC 地址 + SSID 自动区分家里、公司或手机热点；默认仅将「家里」计入运营商宽带对账") {
            VStack(alignment: .leading, spacing: DS.Space.xs) {
                if appState.knownLocations.isEmpty {
                    Text("正在识别当前默认网关与网络位置…")
                        .font(DS.Typography.secondary)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(appState.knownLocations) { loc in
                        let isCurrent = appState.activeLocation?.locationId == loc.locationId
                        HStack(spacing: DS.Space.sm) {
                            Image(systemName: isCurrent ? "checkmark.circle.fill" : "wifi.router")
                                .foregroundStyle(isCurrent ? DS.Colors.statusNormal : .secondary)

                            TextField("位置名称", text: Binding(
                                get: { locationDraftNames[loc.locationId] ?? loc.name },
                                set: { locationDraftNames[loc.locationId] = $0 }
                            ))
                            .textFieldStyle(.roundedBorder)
                            .font(DS.Typography.bodyMedium)
                            .frame(width: 175)
                            .onSubmit {
                                commitLocationRename(loc)
                            }

                            Button("保存名称") {
                                commitLocationRename(loc)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .font(DS.Typography.secondary)

                            VStack(alignment: .leading, spacing: 1) {
                                Text(verbatim: "接口 \(loc.interfaceName)" + (loc.ssid.isEmpty ? "" : " · SSID: \(loc.ssid)"))
                                    .font(DS.Typography.monoCaption)
                                    .foregroundStyle(.secondary)
                                if !loc.gatewayMAC.isEmpty {
                                    Text(verbatim: "网关 MAC: \(loc.gatewayMAC)")
                                        .font(DS.Typography.monoCaption)
                                        .foregroundStyle(.tertiary)
                                }
                            }

                            Spacer()

                            Toggle("计入运营商对账", isOn: Binding(
                                get: { loc.includeInISP },
                                set: { newInclude in
                                    let currentName = locationDraftNames[loc.locationId] ?? loc.name
                                    appState.db.updateLocation(locationId: loc.locationId, name: currentName, includeInISP: newInclude) {
                                        appState.refreshAggregatedStatsAsync()
                                    }
                                }
                            ))
                            .toggleStyle(.switch)
                            .controlSize(.small)
                            .font(DS.Typography.secondaryMedium)
                        }
                        .padding(DS.Space.xs)
                        .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
                    }
                }
            }
        }
    }

    private func commitLocationRename(_ loc: NetworkLocationRecord) {
        let trimmed = (locationDraftNames[loc.locationId] ?? loc.name).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        appState.db.updateLocation(locationId: loc.locationId, name: trimmed, includeInISP: loc.includeInISP) {
            appState.refreshAggregatedStatsAsync()
            statusBannerMessage = "已更新网络位置名称为「\(trimmed)」。"
        }
    }

    // MARK: - 5. A11 路由器 WAN 出口对账（UPnP SSDP + SOAP 及手动账单对比）

    private var routerReconcileCard: some View {
        let cycleMacWanUp = appState.billingCycleBucket.wanUp
        let routerTotalBytes: UInt64? = {
            if let u = upnpResult, u.totalBytesSent > 0 { return u.totalBytesSent }
            if let manualGB = appState.settings.manualRouterWanUploadGB, manualGB > 0 {
                return UInt64(manualGB * 1_000_000_000.0)
            }
            return nil
        }()

        return settingsSectionCard(title: "家庭路由器总出口对账 (UPnP IGD)", icon: "wifi.router.fill", subtitle: "通过 SSDP + SOAP 读取路由器 WAN 口总发送字节（或手动填入宽带账单上行量），计算本机占全家总上行比例") {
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
                        Label(isQueryingUPnP ? "正在通过 SSDP 查询网关…" : "读取路由器 UPnP WAN 流量", systemImage: "antenna.radiowaves.left.and.right")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(isQueryingUPnP)

                    Spacer()

                    Text("或输入宽带账单/路由器总上行 (GB):")
                        .font(DS.Typography.secondary)
                        .foregroundStyle(.secondary)

                    TextField("例如 85", text: $manualRouterUpGBText)
                        .textFieldStyle(.roundedBorder)
                        .font(DS.Typography.monoSmall)
                        .frame(width: 96)
                        .onChange(of: manualRouterUpGBText) { _, val in
                            let t = val.trimmingCharacters(in: .whitespacesAndNewlines)
                            appState.settings.manualRouterWanUploadGB = Double(t)
                        }
                }

                if let info = upnpResult {
                    HStack(spacing: DS.Space.md) {
                        Text(verbatim: "网关：\(info.routerName)")
                            .font(DS.Typography.secondaryMedium)
                        Text(verbatim: "WAN 累计发送：\(Fmt.bytes(info.totalBytesSent))")
                            .font(DS.Typography.monoSmall)
                            .foregroundStyle(DS.Colors.upload)
                        Text(verbatim: "WAN 累计接收：\(Fmt.bytes(info.totalBytesReceived))")
                            .font(DS.Typography.monoSmall)
                            .foregroundStyle(DS.Colors.download)
                    }
                    .padding(DS.Space.xs)
                    .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
                } else if let err = upnpErrorText {
                    Text(verbatim: err)
                        .font(DS.Typography.secondary)
                        .foregroundStyle(.secondary)
                }

                if let routerBytes = routerTotalBytes, routerBytes > 0 {
                    let sharePct = min(100.0, Double(cycleMacWanUp) / Double(routerBytes) * 100.0)
                    HStack(spacing: DS.Space.sm) {
                        DSStatusBadge(level: sharePct >= 70 ? .notice : .normal, customText: String(format: "本机占全家 %.1f%%", sharePct))
                        Text(verbatim: "本周期本机公网上传 \(Fmt.bytes(cycleMacWanUp)) / 全家宽带总上行 \(Fmt.bytes(routerBytes))；其余 \(String(format: "%.1f%%", max(0, 100 - sharePct))) 来自局域网内其他联网设备。")
                            .font(DS.Typography.secondary)
                            .foregroundStyle(.primary.opacity(0.85))
                    }
                    .padding(DS.Space.xs)
                    .background(DS.Colors.upload.opacity(0.08), in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
                }
            }
        }
    }

    // MARK: - 6. A12 局域网同网设备发现（ARP + Bonjour，只展示不抓包）

    private var lanDiscoveryCard: some View {
        settingsSectionCard(title: "局域网同网设备发现 (ARP + Bonjour)", icon: "desktopcomputer.and.arrow.down", subtitle: "只读列出当前局域网活跃设备，不进行任何网络抓包；宽带异常上行常来自同网 NAS、摄像头或手机备份") {
            VStack(alignment: .leading, spacing: DS.Space.sm) {
                HStack {
                    Text("提示：本机之外的同网设备流量不会经过本机网卡，上行账单偏高时可能来自以下其他设备。")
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
                        Label(isScanningLAN ? "正在扫描…" : "扫描同网设备", systemImage: "dot.radiowaves.left.and.right")
                    }
                    .buttonStyle(.bordered)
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
                                        Text(verbatim: "\(dev.ipAddress) · \(dev.macAddress)")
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
                        .buttonStyle(.borderedProminent)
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
        settingsSectionCard(title: "正式对账报告与数据存储", icon: "externaldrive.fill.badge.checkmark", subtitle: "支持生成标准 A4 PDF 对账报告及导出带 UTF-8 BOM 的 Excel/Numbers CSV 与 JSON") {
            VStack(alignment: .leading, spacing: DS.Space.sm) {
                HStack(spacing: DS.Space.xs) {
                    Button {
                        appState.selectedDashboardSection = .report
                    } label: {
                        Label("生成报告 (A4 PDF)…", systemImage: "doc.richtext")
                    }
                    .buttonStyle(.borderedProminent)

                    Button {
                        TrafficExporter.saveWithPanelAsync(format: .dailySummaryCSV, appState: appState) { url in
                            if let url {
                                lastExportedURL = url
                                statusBannerMessage = "已导出按日汇总 CSV：\(url.lastPathComponent)"
                            }
                        }
                    } label: {
                        Label("导出按日汇总 CSV…", systemImage: "tablecells")
                    }

                    Button {
                        TrafficExporter.saveWithPanelAsync(format: .appDailyDetailCSV, appState: appState) { url in
                            if let url {
                                lastExportedURL = url
                                statusBannerMessage = "已导出应用按日明细 CSV：\(url.lastPathComponent)"
                            }
                        }
                    } label: {
                        Label("导出应用明细 CSV…", systemImage: "list.bullet.rectangle")
                    }

                    Button {
                        TrafficExporter.saveWithPanelAsync(format: .fullJSON, appState: appState) { url in
                            if let url {
                                lastExportedURL = url
                                statusBannerMessage = "已导出完整 JSON：\(url.lastPathComponent)"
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

                    Button(role: .destructive) {
                        showResetConfirm = true
                    } label: {
                        Label("清除所有数据…", systemImage: "trash")
                            .foregroundStyle(DS.Colors.statusAnomaly)
                    }
                }
            }
        }
    }

    // MARK: - 9. 关于与三口径说明

    private var aboutCard: some View {
        let sortedIfaces = appState.cumulative64.keys.sorted()
        return settingsSectionCard(title: "关于 NetMeter 3.0 与统计口径声明", icon: "info.circle.fill", subtitle: "版本 3.0.0 (Build 300) · 给普通人看得懂、拿得出手的家庭上行流量对账工具") {
            VStack(alignment: .leading, spacing: DS.Space.xs) {
                Text("• 公网流量：远端不属于私网/链路本地/组播及自定义 CIDR 的可追溯连接增量之和；经本地代理核心（Clash/Mihomo/Surge 等）转发的客户端流量按活跃窗口比例归因展示，绝不与代理核心重复计入总计。")
                    .font(DS.Typography.secondary)
                    .foregroundStyle(.secondary)
                Text("• 局域网流量：10/8、172.16/12、192.168/16、fe80::/10 等内网传输（如 SMB 拷贝、屏幕共享），完全在内网交换机流转，不经过运营商外网。")
                    .font(DS.Typography.secondary)
                    .foregroundStyle(.secondary)
                Text("• 未归类开销：物理网卡总字节 − 公网 − 局域网。主要来自：(1) App 未运行或重启间隙由物理网卡硬件计数器补算的流量（期间无逐进程套接字快照）；(2) 局域网高速下载（如从 NAS 拷贝大文件）时回传的纯 TCP ACK 确认帧（无应用层负载，属内网信号）；(3) 以太网/IP/TCP 协议帧头开销。")
                    .font(DS.Typography.secondary)
                    .foregroundStyle(.secondary)

                if !sortedIfaces.isEmpty {
                    Divider().padding(.vertical, 2)
                    HStack(spacing: DS.Space.sm) {
                        ForEach(sortedIfaces.filter {
                            let st = appState.cumulative64[$0]
                            return (st?.ibytes ?? 0) > 0 || (st?.obytes ?? 0) > 0
                        }, id: \.self) { name in
                            if let st = appState.cumulative64[name] {
                                Text(verbatim: "\(name): ↑ \(Fmt.bytes(st.obytes)) / ↓ \(Fmt.bytes(st.ibytes))")
                                    .font(DS.Typography.monoCaption)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: 6))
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
