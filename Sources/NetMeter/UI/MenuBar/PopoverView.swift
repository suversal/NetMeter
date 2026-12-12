import AppKit
import Charts
import SwiftUI

/// v3.5 Popover 精修（融合 iStat Menus 网络监控与 NetMeter 运营商上行对账）：
/// 常驻上半区（单行头部 + 悬停即刻弹出完整详情的 A1 摘要条 + 60s 居中镜像频谱/平滑面积图 + 峰值速率行）
/// + 零位移固定高度双页签下半区（① 网络与实时：多网卡状态 / 直连与代理双出口 IP 复制与打码 / 实时 PING / 实时与今日进程排行；② 流量对账：今日公网↑↓ / 局域网未归类 / 计费周期 / Top 5 应用）
/// + 常驻底部 iStat 快捷图标栏
struct PopoverView: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var networkControl: NetworkControlService
    @ObservedObject var hoverCoordinator: InterfaceHoverCoordinator
    var onDismissPopover: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var showUnclassifiedPopover = false
    private let initialHoveredPoint: RatePoint?
    @State private var isInsightHovered: Bool
    @State private var insightHoverTask: Task<Void, Never>? = nil
    private enum ReconcileTopDirection: String, CaseIterable, Identifiable {
        case upload = "↑ 上传"
        case download = "↓ 下载"
        var id: String { rawValue }
    }

    @State private var copiedFieldTag: String? = nil
    @State private var copyResetTask: Task<Void, Never>? = nil
    @State private var showAllIPsOverlay: Bool = false
    @State private var showTopCountPicker: Bool = false
    @State private var confirmingQuitApp: Bool = false
    @State private var quitConfirmResetTask: Task<Void, Never>? = nil
    @State private var insightStripMaxY: CGFloat = 110
    @State private var lowerSectionTopY: CGFloat = 236
    @State private var topCountAnchorMaxY: CGFloat = 418
    @State private var reconcileTopDirection: ReconcileTopDirection = .upload

    private let networkCardFixedHeight: CGFloat = 158

    private struct LowerTabMetrics {
        let lowerHeight: CGFloat
        let tab1ProcessCardHeight: CGFloat
        let tab2TopAppsCardHeight: CGFloat
        let tab1NeedsScroll: Bool
        let tab2NeedsScroll: Bool
    }

    private var lowerMetrics: LowerTabMetrics {
        let n = appState.settings.clampedPopoverTopCount
        let countF = CGFloat(n)
        let gapsF = CGFloat(max(0, n - 1))

        let tab1RowsH: CGFloat = countF * 18.0 + gapsF * 2.5
        let tab1ProcRaw: CGFloat = ceil(38.0 + tab1RowsH)
        let tab1TotalRaw: CGFloat = networkCardFixedHeight + 6.0 + tab1ProcRaw

        let tab2RowsH: CGFloat = countF * 22.0 + gapsF * 3.5
        let tab2AppsRaw: CGFloat = ceil(37.5 + tab2RowsH)
        let tab2TotalRaw: CGFloat = 124.0 + tab2AppsRaw

        let unclamped = max(tab1TotalRaw, tab2TotalRaw)
        let activeScreen = NSScreen.screens.first(where: { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) }) ?? NSScreen.main
        let screenVisibleH = activeScreen?.visibleFrame.height ?? 900
        let maxSafeLowerH = max(252, floor(screenVisibleH - 344))
        let finalLower = min(unclamped, maxSafeLowerH)

        return LowerTabMetrics(
            lowerHeight: finalLower,
            tab1ProcessCardHeight: max(92, finalLower - networkCardFixedHeight - 6),
            tab2TopAppsCardHeight: max(108, finalLower - 124),
            tab1NeedsScroll: finalLower < tab1TotalRaw,
            tab2NeedsScroll: finalLower < tab2TotalRaw
        )
    }

    init(
        appState: AppState,
        hoverCoordinator: InterfaceHoverCoordinator? = nil,
        onDismissPopover: @escaping () -> Void,
        initialHoveredPoint: RatePoint? = nil,
        initialInsightHovered: Bool = false
    ) {
        self.appState = appState
        self._networkControl = ObservedObject(wrappedValue: appState.networkControl)
        _hoverCoordinator = ObservedObject(wrappedValue: hoverCoordinator ?? InterfaceHoverCoordinator())
        self.onDismissPopover = onDismissPopover
        self.initialHoveredPoint = initialHoveredPoint
        _isInsightHovered = State(initialValue: initialInsightHovered)
    }

    private func triggerCopiedFeedback(tag: String, durationNs: UInt64 = 1_200_000_000) {
        copiedFieldTag = tag
        copyResetTask?.cancel()
        copyResetTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: durationNs)
            guard !Task.isCancelled else { return }
            copiedFieldTag = nil
        }
    }

    var body: some View {
        let metrics = lowerMetrics

        DSInstantTooltipHost(coordinateSpaceName: "popoverTooltipSpace") {
            let shellShape = RoundedRectangle(cornerRadius: DS.Glass.Radius.xxxxl, style: .continuous)

            VStack(spacing: 8) {
                lightHeaderRow

                if let dead = networkControl.deadProxyAlert {
                    popoverDeadProxyBanner(dead)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }

                if appState.isHotspotActive && appState.settings.hotspotGuardEnabled {
                    PopoverHotspotGuardBanner(appState: appState, live: appState.live)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }

                if !appState.nettopAvailable {
                    degradedBanner
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }

                insightSentenceStrip

                // 实时速率区直接裸浮于单壳液态玻璃之上（留足呼吸感，不叠双层玻璃）
                let isRateCardHovered = (hoverCoordinator.activeAnchor == .rateCard)
                PopoverRealtimePanelView(
                    appState: appState,
                    live: appState.live,
                    initialHoveredPoint: initialHoveredPoint
                )
                .overlay(
                    RoundedRectangle(cornerRadius: DS.Glass.Radius.lg, style: .continuous)
                        .strokeBorder(isRateCardHovered ? DS.Glass.Accent.blue.opacity(0.75) : Color.clear, lineWidth: 1.2)
                )
                .background(anchorGeometryTracker(.rateCard))
                .onHover { hovering in
                    hoverCoordinator.setTriggerHover(anchor: .rateCard, target: .rateHistory, hovering: hovering)
                }

                middleTabSwitcher

                // 下半区采用单层暗色哑光内嵌卡（圆角 14pt = 外壳 26pt - 内边距 12pt 严格同心）
                ZStack(alignment: .top) {
                    if appState.settings.popoverSelectedTab == .liveNetwork {
                        liveNetworkTabContent(metrics: metrics)
                            .transition(.asymmetric(
                                insertion: .opacity.combined(with: .offset(y: 4)),
                                removal: .opacity
                            ))
                    } else {
                        reconcileTabContent(metrics: metrics)
                            .transition(.asymmetric(
                                insertion: .opacity.combined(with: .offset(y: 4)),
                                removal: .opacity
                            ))
                    }
                }
                .animation(DS.Motion.stageTransition, value: appState.settings.popoverSelectedTab)
                .frame(height: metrics.lowerHeight, alignment: .top)
                .background(
                    GeometryReader { geo in
                        let minY = geo.frame(in: .named("popoverTooltipSpace")).minY
                        Color.clear
                            .onAppear { if minY > 0 { lowerSectionTopY = minY } }
                            .onChange(of: minY) { _, v in if v > 0 && abs(lowerSectionTopY - v) > 0.5 { lowerSectionTopY = v } }
                    }
                )

                LiquidGlassHairlineDivider(horizontalInset: 2)

                VStack(spacing: 7) {
                    popoverQuickControlBar
                    footerQuickActionBar
                }
            }
            .padding(12)
            .frame(width: 372)
            .fixedSize(horizontal: false, vertical: true)
            .liquidGlassModule(in: shellShape, curve: .unifiedShell)
            .padding(4)
            .background(Color.clear)
            .overlay(alignment: .topLeading) {
                if isInsightHovered {
                    GeometryReader { geo in
                        let topOffset: CGFloat = max(72, insightStripMaxY + 4)
                        let maxAvailableH = max(140, geo.size.height - topOffset - DS.Space.sm)

                        DSInsightPreviewOverlayCard(
                            insight: appState.dailyInsight,
                            footerHint: "点击卡片可打开主窗口概览",
                            maxHeight: maxAvailableH
                        )
                        .frame(width: geo.size.width - DS.Space.sm * 2, height: maxAvailableH, alignment: .top)
                        .padding(.horizontal, DS.Space.sm)
                        .padding(.top, topOffset)
                    }
                    .zIndex(60)
                    .allowsHitTesting(false)
                    .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .top)))
                }

                if showAllIPsOverlay && !isInsightHovered {
                    GeometryReader { geo in
                        let topOffset: CGFloat = max(116, min(lowerSectionTopY - 6, geo.size.height - 190))
                        let maxCardH = max(160, geo.size.height - topOffset - DS.Space.sm)

                        ZStack(alignment: .topLeading) {
                            // 点击卡片外部空白区域立即关闭浮层
                            Color.black.opacity(0.001)
                                .frame(width: geo.size.width, height: geo.size.height)
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    withAnimation(DS.Motion.disclosure) {
                                        showAllIPsOverlay = false
                                    }
                                }

                            PopoverAllIPsFloatingCardView(
                                appState: appState,
                                diagnostics: appState.diagnostics,
                                maxHeight: maxCardH,
                                showAllIPsOverlay: $showAllIPsOverlay,
                                copiedFieldTag: $copiedFieldTag,
                                onTriggerCopiedFeedback: { triggerCopiedFeedback(tag: $0) }
                            )
                            .frame(width: geo.size.width - DS.Space.sm * 2, height: maxCardH, alignment: .top)
                            .padding(.horizontal, DS.Space.sm)
                            .padding(.top, topOffset)
                        }
                    }
                    .zIndex(75)
                    .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .top)))
                }

                if showTopCountPicker && !isInsightHovered {
                    GeometryReader { geo in
                        let cardTopOffset: CGFloat = min(max(200, topCountAnchorMaxY + 4), geo.size.height - 46)

                        ZStack(alignment: .topTrailing) {
                            Color.black.opacity(0.001)
                                .frame(width: geo.size.width, height: geo.size.height)
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    withAnimation(DS.Motion.disclosure) {
                                        showTopCountPicker = false
                                    }
                                }

                            topCountFloatingBar
                                .padding(.trailing, DS.Space.sm + 8)
                                .padding(.top, cardTopOffset)
                        }
                    }
                    .zIndex(80)
                    .transition(.opacity.combined(with: .scale(scale: 0.94, anchor: .topTrailing)))
                }
            }
        }
        .onExitCommand {
            if showAllIPsOverlay {
                withAnimation(DS.Motion.hoverMicro) {
                    showAllIPsOverlay = false
                }
            } else if showTopCountPicker {
                withAnimation(DS.Motion.hoverMicro) {
                    showTopCountPicker = false
                }
            } else if confirmingQuitApp {
                quitConfirmResetTask?.cancel()
                quitConfirmResetTask = nil
                withAnimation(DS.Motion.hoverMicro) {
                    confirmingQuitApp = false
                }
            } else {
                onDismissPopover()
            }
        }
        .onDisappear {
            insightHoverTask?.cancel()
            insightHoverTask = nil
            copyResetTask?.cancel()
            copyResetTask = nil
            quitConfirmResetTask?.cancel()
            quitConfirmResetTask = nil
            confirmingQuitApp = false
            showAllIPsOverlay = false
            showTopCountPicker = false
            hoverCoordinator.dismissImmediately()
        }
        .environment(\.dsPalette, appState.settings.accentPalette)
        .environment(\.dsBandwidthUnit, appState.settings.bandwidthUnit)
    }

    // MARK: - 1. 轻量单行头部（左侧当前网络悬停亦可唤出同源侧边网络详情）

    private var lightHeaderRow: some View {
        let isHeaderActive = (hoverCoordinator.activeAnchor == .headerNetwork)
        let masked = appState.settings.maskPublicIPs
        let rawTitle = appState.activeLocation?.name ?? appState.networkSummary.networkTitle
        let displayTitle: String = {
            guard masked else { return rawTitle }
            let ssid = appState.networkSummary.ssid
            if !ssid.isEmpty && rawTitle == ssid {
                return Fmt.maskSSID(rawTitle, masked: true)
            }
            return Fmt.maskIP(rawTitle, masked: true)
        }()

        return HStack(spacing: 6) {
            Button {
                let primaryKind: HoveredInterfaceKind = appState.networkSummary.isWiFi
                    ? .wifi
                    : appState.diagnostics.primaryInterfaceKind
                hoverCoordinator.toggleTrigger(anchor: .headerNetwork, target: .interface(primaryKind))
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: appState.networkSummary.isWiFi ? "wifi" : "cable.connector.horizontal")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(appState.networkSummary.localIP == "—" ? DS.Glass.Ink.tertiary : DS.Glass.Accent.blue)

                    Text(verbatim: displayTitle)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(DS.Glass.Ink.primary)
                        .lineLimit(1)

                    Text("·")
                        .foregroundStyle(DS.Glass.Ink.tertiary)

                    Text(verbatim: Fmt.maskIP(appState.networkSummary.localIP, masked: masked))
                        .font(DS.Typography.monoSmall)
                        .monospacedDigit()
                        .foregroundStyle(DS.Glass.Ink.secondary)
                        .lineLimit(1)
                }
                .liquidGlassTextShadow()
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(
                    Capsule(style: .continuous)
                        .fill(isHeaderActive ? DS.Glass.Accent.blue.opacity(0.20) : Color.clear)
                )
                .overlay(
                    Capsule(style: .continuous)
                        .strokeBorder(isHeaderActive ? DS.Glass.Accent.blue.opacity(0.65) : Color.clear, lineWidth: 0.75)
                )
            }
            .buttonStyle(.plain)
            .dsPointingHand()
            .accessibilityLabel("当前网络 \(displayTitle)，点击展开网络接口详情")
            .background(anchorGeometryTracker(.headerNetwork))
            .contentShape(Rectangle())
            .onHover { hovering in
                let primaryKind: HoveredInterfaceKind = appState.networkSummary.isWiFi
                    ? .wifi
                    : appState.diagnostics.primaryInterfaceKind
                hoverCoordinator.setTriggerHover(
                    anchor: .headerNetwork,
                    target: .interface(primaryKind),
                    hovering: hovering
                )
            }

            Spacer(minLength: 4)

            HStack(spacing: 6) {
                PopoverIconActionButton(
                    id: "pop_hdr_dashboard",
                    symbol: "macwindow",
                    tooltip: "打开主窗口",
                    preferredEdge: .bottom,
                    size: CGSize(width: 26, height: 26)
                ) {
                    onDismissPopover()
                    appState.openDashboard(section: .overview)
                }

                PopoverIconActionButton(
                    id: "pop_hdr_settings",
                    symbol: "gearshape",
                    tooltip: "打开设置",
                    preferredEdge: .bottom,
                    size: CGSize(width: 26, height: 26)
                ) {
                    onDismissPopover()
                    appState.openDashboard(section: .settings)
                }
            }
        }
        .frame(height: 28)
    }

    private var degradedBanner: some View {
        HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(DS.Glass.Accent.amber)
                .font(.system(size: 10.5))
            Text("暂无法按应用统计，当前仅显示总流量")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(DS.Glass.Ink.primary)
                .lineLimit(1)
            Spacer()
        }
        .padding(.horizontal, 10)
        .frame(height: 26)
        .background(DS.Glass.Accent.amber.opacity(0.14), in: RoundedRectangle(cornerRadius: DS.Glass.Radius.md, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: DS.Glass.Radius.md, style: .continuous)
                .strokeBorder(DS.Glass.Accent.amber.opacity(0.32), lineWidth: 0.5)
        )
    }

    // MARK: - 2. A1 单句结论条（悬停在侧边联动弹出同源完整诊断详情，不遮挡主弹窗图表）

    private var insightSentenceStrip: some View {
        let isActive = (hoverCoordinator.activeAnchor == .insightStrip) || isInsightHovered
        let levelAccent: Color = {
            switch appState.dailyInsight.level {
            case .normal: return DS.Glass.Accent.emerald
            case .notice: return DS.Glass.Accent.amber
            case .anomaly: return DS.Glass.Accent.coral
            }
        }()

        return Button {
            insightHoverTask?.cancel()
            isInsightHovered = false
            hoverCoordinator.dismissImmediately()
            onDismissPopover()
            appState.openDashboard(section: .overview)
        } label: {
            HStack(alignment: .center, spacing: 7) {
                Circle()
                    .fill(levelAccent)
                    .frame(width: 7, height: 7)
                    .shadow(color: levelAccent.opacity(0.65), radius: 3)

                Text(verbatim: appState.dailyInsight.headline)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(DS.Glass.Ink.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .frame(minHeight: 36)
            .background(
                levelAccent.opacity(isActive ? 0.16 : 0.09),
                in: RoundedRectangle(cornerRadius: DS.Glass.Radius.lg, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: DS.Glass.Radius.lg, style: .continuous)
                    .strokeBorder(levelAccent.opacity(isActive ? 0.58 : 0.24), lineWidth: 0.65)
            )
        }
        .buttonStyle(.plain)
        .dsPointingHand()
        .background(
            GeometryReader { geo in
                let rect = geo.frame(in: .named("popoverTooltipSpace"))
                Color.clear
                    .onAppear {
                        hoverCoordinator.recordAnchorMidY(rect.midY, for: .insightStrip)
                        if rect.maxY > 0 { insightStripMaxY = rect.maxY }
                    }
                    .onChange(of: rect.midY) { _, newMid in
                        hoverCoordinator.recordAnchorMidY(newMid, for: .insightStrip)
                    }
                    .onChange(of: rect.maxY) { _, newMax in
                        if newMax > 0 && abs(insightStripMaxY - newMax) > 0.5 {
                            insightStripMaxY = newMax
                        }
                    }
            }
        )
        .onHover { hovering in
            hoverCoordinator.setTriggerHover(anchor: .insightStrip, target: .insight, hovering: hovering)
        }
    }

    // MARK: - 4. 中部统一分段双标签切换器

    private var middleTabSwitcher: some View {
        LiquidGlassSegmentedControl(
            selection: Binding(
                get: { appState.settings.popoverSelectedTab },
                set: { newTab in
                    showTopCountPicker = false
                    hoverCoordinator.dismissImmediately()
                    withAnimation(DS.Motion.stageTransition) {
                        appState.settings.popoverSelectedTab = newTab
                    }
                }
            ),
            options: PopoverTabSelection.allCases.map { tab in
                DSSegmentedOption(
                    tab,
                    tab.title,
                    icon: tab == .liveNetwork ? "antenna.radiowaves.left.and.right" : "checkmark.shield"
                )
            },
            height: 28,
            fontSize: 11,
            horizontalPadding: 14,
            fillWidth: true
        )
        .frame(maxWidth: .infinity)
    }

    // MARK: - 5A. 页签 ①「网络与实时」（动态适配 Top N 行数且与页签 ② 严格等高零跳动）

    private func liveNetworkTabContent(metrics: LowerTabMetrics) -> some View {
        VStack(spacing: 6) {
            PopoverNetworkAndIPCardView(
                appState: appState,
                diagnostics: appState.diagnostics,
                hoverCoordinator: hoverCoordinator,
                showAllIPsOverlay: $showAllIPsOverlay,
                copiedFieldTag: $copiedFieldTag,
                onTriggerCopiedFeedback: { triggerCopiedFeedback(tag: $0) }
            )
            .frame(height: networkCardFixedHeight)

            liveAndTodayProcessesCard(metrics: metrics)
                .frame(height: metrics.tab1ProcessCardHeight)
        }
        .frame(height: metrics.lowerHeight, alignment: .top)
    }

    private func anchorGeometryTracker(_ anchor: PopoverHoverAnchor) -> some View {
        GeometryReader { geo in
            let midY = geo.frame(in: .named("popoverTooltipSpace")).midY
            Color.clear
                .onAppear {
                    hoverCoordinator.recordAnchorMidY(midY, for: anchor)
                }
                .onChange(of: midY) { _, newValue in
                    hoverCoordinator.recordAnchorMidY(newValue, for: anchor)
                }
        }
    }

    // MARK: - 进程排行卡片（支持「实时网速」与「今日公网」一键切换，支持自定义 Top 3~15 数量）

    private func liveAndTodayProcessesCard(metrics: LowerTabMetrics) -> some View {
        let sortMode = appState.settings.popoverProcessSort
        let topCount = appState.settings.clampedPopoverTopCount

        let rowsList = PopoverLiveProcessRowsList(
            appState: appState,
            live: appState.live,
            sortMode: sortMode,
            topCount: topCount,
            onDismissPopover: onDismissPopover
        )

        return LiquidGlassInsetCard(cornerRadius: DS.Glass.Radius.lg, padding: 8) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 4) {
                    Text("活跃应用")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(DS.Glass.Ink.secondary)

                    LiquidGlassSegmentedControl(
                        selection: $appState.settings.popoverProcessSort,
                        options: PopoverProcessSortMode.allCases.map { DSSegmentedOption($0, $0.title) },
                        height: 20,
                        fontSize: 9.5,
                        horizontalPadding: 7
                    )

                    Spacer(minLength: 4)

                    topCountCapsuleButton(topCount: topCount, tooltipId: "pop_live_top_cnt")

                    Button("全部 ›") {
                        onDismissPopover()
                        appState.openDashboard(section: .apps)
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(DS.Glass.Accent.blue)
                    .dsPointingHand()
                }
                .frame(height: 20)

                if metrics.tab1NeedsScroll {
                    ScrollView(.vertical, showsIndicators: true) {
                        rowsList
                    }
                } else {
                    rowsList
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    // MARK: - 5B. 页签 ②「流量对账」（动态适配 Top N 行数且与页签 ① 严格等高零跳动）

    private func reconcileTabContent(metrics: LowerTabMetrics) -> some View {
        VStack(spacing: 6) {
            todayHeroAndLanSection
                .frame(height: 76)

            billingCycleCompactRow
                .frame(height: 36)

            topAppsSection(metrics: metrics)
                .frame(height: metrics.tab2TopAppsCardHeight)
        }
        .frame(height: metrics.lowerHeight, alignment: .top)
    }

    private var todayHeroAndLanSection: some View {
        let t = appState.todayBucket
        let dailyUpQuotaHint: String? = {
            guard let dailyQ = appState.settings.dailyWanUploadQuotaGB, dailyQ.isFinite, dailyQ > 0 else { return nil }
            let pct = Int(min(999, round(Double(t.wanUp) / (dailyQ * 1_000_000_000.0) * 100.0)))
            return "配额 \(pct)%"
        }()

        return VStack(spacing: 4) {
            HStack(spacing: DS.Space.xs) {
                todayBigCard(
                    title: "今日公网 ↑",
                    bytes: t.wanUp,
                    yesterday: appState.yesterdaySamePeriodBucket.wanUp,
                    quotaBadge: dailyUpQuotaHint,
                    accent: DS.Colors.upload
                )
                todayBigCard(
                    title: "今日公网 ↓",
                    bytes: t.wanDown,
                    yesterday: appState.yesterdaySamePeriodBucket.wanDown,
                    quotaBadge: nil,
                    accent: DS.Colors.download
                )
            }
            .frame(height: 54)

            HStack(spacing: 4) {
                Text(verbatim: "局域网 ↑\(Fmt.bytes(t.lanUp)) ↓\(Fmt.bytes(t.lanDown))")
                    .font(.system(size: 10, design: .monospaced))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .foregroundStyle(DS.Colors.lan)
                Text("·")
                    .foregroundStyle(.tertiary)
                Text(verbatim: "未归类 ↑\(Fmt.bytes(t.unclassifiedUp))")
                    .font(.system(size: 10, design: .monospaced))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .foregroundStyle(.secondary)

                Spacer(minLength: 2)

                Button {
                    showUnclassifiedPopover.toggle()
                } label: {
                    Image(systemName: "info.circle")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .dsPointingHand()
                .popover(isPresented: $showUnclassifiedPopover, arrowEdge: .bottom) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("流量统计说明")
                            .font(.system(size: 12, weight: .semibold))
                        Text("局域网传输（如 NAS 共享、隔空投送）仅在内网流转，不计入宽带账单；「未归类」包含应用未运行期间的流量差额及底层网络协议开销。")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(DS.Space.sm)
                    .frame(width: 280)
                }
            }
            .padding(.horizontal, 6)
            .frame(height: 18)
        }
    }

    private func todayBigCard(title: String, bytes: UInt64, yesterday: UInt64, quotaBadge: String?, accent: Color) -> some View {
        let delta = Fmt.deltaPercentText(today: bytes, yesterday: yesterday)
        let rightTag = quotaBadge ?? delta.text
        return LiquidGlassInsetCard(cornerRadius: DS.Glass.Radius.lg, padding: 8) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 3) {
                    Text(verbatim: title)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(DS.Glass.Ink.secondary)
                        .lineLimit(1)
                    Spacer(minLength: 2)
                    Text(verbatim: rightTag)
                        .font(.system(size: 9, weight: .medium, design: .rounded))
                        .monospacedDigit()
                        .lineLimit(1)
                        .foregroundStyle(
                            quotaBadge != nil
                                ? accent
                                : (delta.isUp == nil ? DS.Glass.Ink.secondary : (delta.isUp == true ? DS.Glass.Accent.amber : DS.Glass.Accent.emerald))
                        )
                }
                .frame(height: 13)
                DSMetricBytesText(bytes: bytes, size: 17.5, color: accent)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        }
    }

    private var billingCycleCompactRow: some View {
        let range = TimeBucket.billingCycleRange(startDay: appState.settings.billingStartDay)
        let cyc = appState.billingCycleBucket
        let rawUpQ = appState.settings.monthlyWanUploadQuotaGB ?? 0
        let rawDownQ = appState.settings.monthlyWanDownloadQuotaGB ?? 0
        let upQuotaBytes = (rawUpQ.isFinite && rawUpQ > 0) ? (rawUpQ * 1_000_000_000.0) : 0
        let downQuotaBytes = (rawDownQ.isFinite && rawDownQ > 0) ? (rawDownQ * 1_000_000_000.0) : 0

        let ratio: Double = {
            if upQuotaBytes > 0 { return Double(cyc.wanUp) / upQuotaBytes }
            if downQuotaBytes > 0 { return Double(cyc.wanDown) / downQuotaBytes }
            return cyc.totalUp > 0 ? Double(cyc.wanUp) / Double(max(1, cyc.totalUp)) : 0
        }()
        let tint: Color = {
            if upQuotaBytes > 0 {
                return ratio >= 1.0 ? DS.Colors.statusAnomaly : (ratio >= 0.8 ? DS.Colors.statusNotice : DS.Colors.upload)
            }
            if downQuotaBytes > 0 {
                return ratio >= 1.0 ? DS.Colors.statusAnomaly : (ratio >= 0.8 ? DS.Colors.statusNotice : DS.Colors.download)
            }
            return DS.Colors.upload.opacity(0.65)
        }()

        let upPctSuffix = upQuotaBytes > 0 ? String(format: " (%.0f%%)", min(999, Double(cyc.wanUp) / upQuotaBytes * 100.0)) : ""
        let downPctSuffix = downQuotaBytes > 0 ? String(format: " (%.0f%%)", min(999, Double(cyc.wanDown) / downQuotaBytes * 100.0)) : ""

        return LiquidGlassInsetCard(cornerRadius: DS.Glass.Radius.lg, padding: 7) {
            VStack(alignment: .leading, spacing: 3.5) {
                HStack(spacing: 4) {
                    Text(verbatim: "本周期（\(Fmt.shortDateFormatter.string(from: range.start))起）")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(DS.Glass.Ink.secondary)
                        .lineLimit(1)
                        .layoutPriority(1)
                    Spacer(minLength: 2)
                    Text(verbatim: "↑\(Fmt.bytes(cyc.wanUp))\(upPctSuffix) · ↓\(Fmt.bytes(cyc.wanDown))\(downPctSuffix)")
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(DS.Glass.Ink.primary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.84)
                }
                .frame(height: 13)

                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.white.opacity(0.10))
                        Capsule()
                            .fill(tint)
                            .frame(width: max(4, geo.size.width * min(1.0, max(0, ratio))))
                    }
                }
                .frame(height: 4)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    private func topAppsSection(metrics: LowerTabMetrics) -> some View {
        let isUpload = (reconcileTopDirection == .upload)
        let topCount = appState.settings.clampedPopoverTopCount
        let apps = isUpload ? appState.topWanUploadApps : appState.topWanDownloadApps
        let maxVal = max(1, isUpload ? (apps.first?.wanUp ?? 1) : (apps.first?.wanDown ?? 1))
        let totalWan = max(1, isUpload ? appState.todayBucket.wanUp : appState.todayBucket.wanDown)
        let accentColor = isUpload ? DS.Colors.upload : DS.Colors.download
        let barGradient = isUpload ? DS.Colors.uploadGradient : DS.Colors.downloadChartGradient

        let appsRowsView = VStack(spacing: 3.5) {
            ForEach(apps.prefix(topCount)) { app in
                let metricBytes = isUpload ? app.wanUp : app.wanDown
                Button {
                    onDismissPopover()
                    appState.openDashboard(section: .apps, focusProcess: app.process)
                } label: {
                    HStack(spacing: 6) {
                        Image(nsImage: AppResolver.shared.icon(rawName: app.process, bundleId: app.bundleId, path: app.path))
                            .resizable()
                            .frame(width: 17, height: 17)

                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 4) {
                                Text(verbatim: app.displayName)
                                    .font(.system(size: 11, weight: .medium))
                                    .lineLimit(1)
                                if app.isProxiedEstimate {
                                    Text("经代理")
                                        .font(.system(size: 8, weight: .semibold))
                                        .foregroundStyle(DS.Colors.download)
                                        .padding(.horizontal, 4)
                                        .padding(.vertical, 0.5)
                                        .background(DS.Colors.download.opacity(0.14), in: Capsule())
                                        .fixedSize()
                                }
                                Spacer(minLength: 4)
                                Text(verbatim: (app.isProxiedEstimate ? "≈ " : "") + Fmt.bytes(metricBytes))
                                    .font(.system(size: 10, weight: .semibold, design: .rounded))
                                    .monospacedDigit()
                                    .lineLimit(1)
                                    .foregroundStyle(accentColor)
                                    .frame(minWidth: 56, alignment: .trailing)
                                let rawPct = Double(metricBytes) / Double(totalWan) * 100.0
                                Text(verbatim: (rawPct > 0 && rawPct < 1.0) ? "<1%" : String(format: "%2.0f%%", min(100, rawPct)))
                                    .font(.system(size: 8.5, design: .monospaced))
                                    .monospacedDigit()
                                    .lineLimit(1)
                                    .foregroundStyle(.secondary)
                                    .frame(width: 26, alignment: .trailing)
                            }

                            GeometryReader { geo in
                                ZStack(alignment: .leading) {
                                    Capsule().fill(Color.primary.opacity(0.07))
                                    Capsule()
                                        .fill(barGradient)
                                        .frame(width: max(4, geo.size.width * (Double(metricBytes) / Double(maxVal))))
                                }
                            }
                            .frame(height: 2.5)
                        }
                    }
                    .frame(height: 22)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .dsPointingHand()
            }
            Spacer(minLength: 0)
        }

        return LiquidGlassInsetCard(cornerRadius: DS.Glass.Radius.lg, padding: 8) {
            VStack(alignment: .leading, spacing: 3.5) {
                HStack(spacing: 5) {
                    Text("今日公网排行")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(DS.Glass.Ink.secondary)

                    LiquidGlassSegmentedControl(
                        selection: $reconcileTopDirection,
                        options: ReconcileTopDirection.allCases.map { DSSegmentedOption($0, $0.rawValue) },
                        height: 20,
                        fontSize: 9.5,
                        horizontalPadding: 6
                    )

                    Spacer(minLength: 4)

                    topCountCapsuleButton(topCount: topCount, tooltipId: "pop_reconcile_top_cnt")

                    Button("全部 ›") {
                        onDismissPopover()
                        appState.openDashboard(section: .apps)
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(DS.Glass.Accent.blue)
                    .dsPointingHand()
                }
                .frame(height: 20)

                if apps.isEmpty {
                    Text(isUpload ? "今日暂无公网上传应用记录" : "今日暂无公网下载应用记录")
                        .font(.system(size: 10.5))
                        .foregroundStyle(DS.Glass.Ink.tertiary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if metrics.tab2NeedsScroll {
                    ScrollView(.vertical, showsIndicators: true) {
                        appsRowsView
                    }
                } else {
                    appsRowsView
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    private func topCountCapsuleButton(topCount: Int, tooltipId: String) -> some View {
        Button {
            withAnimation(DS.Motion.hoverMicro) {
                showTopCountPicker.toggle()
            }
        } label: {
            HStack(spacing: 2) {
                Text(verbatim: "Top \(topCount)")
                    .font(.system(size: 9, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                Image(systemName: showTopCountPicker ? "chevron.up" : "chevron.down")
                    .font(.system(size: 7, weight: .bold))
            }
            .foregroundStyle(showTopCountPicker ? DS.Colors.download : .secondary)
            .padding(.horizontal, 5.5)
            .padding(.vertical, 2)
            .background(
                showTopCountPicker ? DS.Colors.download.opacity(0.15) : Color.primary.opacity(0.065),
                in: Capsule()
            )
        }
        .buttonStyle(.plain)
        .dsPointingHand()
        .background(
            GeometryReader { geo in
                let maxY = geo.frame(in: .named("popoverTooltipSpace")).maxY
                Color.clear
                    .onAppear { if maxY > 0 { topCountAnchorMaxY = maxY } }
                    .onChange(of: maxY) { _, v in if v > 0 && abs(topCountAnchorMaxY - v) > 0.5 { topCountAnchorMaxY = v } }
            }
        )
        .dsTooltip("点击调整 Top 排行显示数量", id: tooltipId)
    }

    private var topCountFloatingBar: some View {
        let cur = appState.settings.clampedPopoverTopCount

        return HStack(spacing: 4) {
            Text("显示数量")
                .font(.system(size: 9.5, weight: .medium))
                .foregroundStyle(.secondary)
                .padding(.leading, 2)

            ForEach(AppSettingsData.supportedPopoverTopCounts, id: \.self) { count in
                let selected = (cur == count)
                Button {
                    appState.settings.popoverTopCount = count
                    withAnimation(DS.Motion.hoverMicro) {
                        showTopCountPicker = false
                    }
                } label: {
                    Text(verbatim: "\(count)")
                        .font(.system(size: 10, weight: selected ? .bold : .medium, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(selected ? .white : .primary)
                        .frame(minWidth: 22, minHeight: 20)
                        .background(
                            selected ? DS.Colors.download : Color.primary.opacity(0.06),
                            in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                        )
                }
                .buttonStyle(.plain)
                .dsPointingHand()
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background {
            ZStack {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(.ultraThickMaterial)
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(DS.Colors.floatingPopoverSurface(colorScheme))
            }
        }
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(DS.Colors.download.opacity(colorScheme == .dark ? 0.42 : 0.28), lineWidth: 1)
        )
        .shadow(
            color: Color.black.opacity(colorScheme == .dark ? 0.45 : 0.16),
            radius: 10,
            x: 0,
            y: 5
        )
    }

    // MARK: - 5b. 常驻高频网络控制快捷条（DNS 快切 · 系统代理一键开关 · 刷新缓存 · 工具箱）

    private func popoverDeadProxyBanner(_ dead: DeadProxyAlert) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "bolt.trianglebadge.exclamationmark.fill")
                .font(.system(size: 11.5))
                .foregroundStyle(DS.Colors.statusAnomaly)
            Text(verbatim: "系统代理 (\(dead.endpoint)) 无响应，可能断网")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
            Spacer(minLength: 4)
            Button {
                networkControl.disableDeadProxyImmediately()
            } label: {
                Text("一键关闭")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(DS.Colors.statusAnomaly, in: Capsule())
            }
            .buttonStyle(.plain)
            .fixedSize()
        }
        .padding(.horizontal, 9)
        .frame(height: 28)
        .background(DS.Colors.statusAnomaly.opacity(colorScheme == .dark ? 0.18 : 0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(DS.Colors.statusAnomaly.opacity(0.40), lineWidth: 0.8)
        )
    }

    private var popoverQuickControlBar: some View {
        let proxyOn = networkControl.proxySnapshot.anyEnabled
        let dnsFlushed = (copiedFieldTag == "pop_dns_flushed")

        return HStack(spacing: 5) {
            // 1. DNS 快切下拉胶囊（同源暗色微极光玻璃下拉面板）
            let dnsItems: [DSAuroraMenuItem] = {
                var list = networkControl.allDNSPresets.map { preset in
                    DSAuroraMenuItem(
                        id: preset.id,
                        title: preset.name,
                        subtitle: preset.servers.first ?? "自动",
                        icon: "globe",
                        isSelected: networkControl.activePresetLabel == preset.name
                    ) {
                        networkControl.applyDNSPreset(preset)
                    }
                }
                list.append(
                    DSAuroraMenuItem(id: "dns_manage", title: "并发测速与管理 DNS…", icon: "speedometer", isDividerBefore: true) {
                        onDismissPopover()
                        appState.openDashboard(section: .networkControl)
                    }
                )
                return list
            }()

            DSAuroraDropdownMenu(items: dnsItems, width: 224, alignTrailing: false) { isOpen in
                HStack(spacing: 4) {
                    Image(systemName: "globe")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(DS.Glass.Accent.blue)
                    Text(verbatim: networkControl.activePresetLabel)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(DS.Glass.Ink.primary)
                        .lineLimit(1)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 7.5, weight: .bold))
                        .foregroundStyle(DS.Glass.Ink.secondary)
                        .rotationEffect(.degrees(isOpen ? 180 : 0))
                }
                .liquidGlassTextShadow()
                .padding(.horizontal, 8)
                .frame(maxWidth: .infinity)
                .frame(height: 26)
                .liquidGlassControl(
                    in: Capsule(style: .continuous),
                    tint: isOpen ? DS.Glass.Accent.blue : .white,
                    tintOpacity: isOpen ? 0.22 : DS.Glass.ButtonWhiteTint.secondaryRest,
                    scaleOnInteract: false
                )
            }
            .frame(maxWidth: .infinity)
            .frame(height: 26)

                // 2. 系统代理一键开关胶囊
                Button {
                    networkControl.setUnifiedSystemProxy(enabled: !proxyOn)
                } label: {
                    HStack(spacing: 3.5) {
                        Circle()
                            .fill(proxyOn ? DS.Glass.Accent.emerald : DS.Glass.Ink.tertiary)
                            .frame(width: 5.5, height: 5.5)
                            .shadow(color: proxyOn ? DS.Glass.Accent.emerald.opacity(0.65) : .clear, radius: 2.5)
                        Text(verbatim: proxyOn ? "代理:\(networkControl.proxySnapshot.httpPort)" : "代理")
                            .font(.system(size: 10.5, weight: proxyOn ? .semibold : .medium))
                            .foregroundStyle(proxyOn ? DS.Glass.Ink.primary : DS.Glass.Ink.secondary)
                            .lineLimit(1)
                    }
                    .liquidGlassTextShadow()
                    .padding(.horizontal, 8)
                    .frame(height: 26)
                    .liquidGlassControl(
                        in: Capsule(style: .continuous),
                        tint: proxyOn ? DS.Glass.Accent.blue : .white,
                        tintOpacity: proxyOn ? 0.24 : DS.Glass.ButtonWhiteTint.secondaryRest
                    )
                }
                .buttonStyle(.plain)
                .fixedSize()
                .dsPointingHand()
                .dsTooltip(proxyOn ? "点击一键关闭系统代理" : "点击开启系统代理 (127.0.0.1:\(networkControl.preferredProxyPort))", id: "pop_qc_proxy")

                // 3. 一键刷新 DNS 缓存
                Button {
                    networkControl.flushDNSCache(deepSystemFlush: false)
                    triggerCopiedFeedback(tag: "pop_dns_flushed", durationNs: 1_400_000_000)
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: dnsFlushed ? "checkmark.circle.fill" : "sparkles")
                            .font(.system(size: 9.5, weight: .semibold))
                        Text(dnsFlushed ? "已清" : "清 DNS")
                            .font(.system(size: 10.5, weight: .medium))
                            .lineLimit(1)
                    }
                    .foregroundStyle(dnsFlushed ? DS.Glass.Accent.emerald : DS.Glass.Ink.primary)
                    .liquidGlassTextShadow()
                    .padding(.horizontal, 7.5)
                    .frame(height: 26)
                    .liquidGlassControl(
                        in: Capsule(style: .continuous),
                        tint: dnsFlushed ? DS.Glass.Accent.emerald : .white,
                        tintOpacity: dnsFlushed ? 0.20 : DS.Glass.ButtonWhiteTint.secondaryRest
                    )
                }
                .buttonStyle(.plain)
                .fixedSize()
                .dsPointingHand()
                .dsTooltip("一键刷新本机 DNS 解析缓存", id: "pop_qc_flush")

                // 4. IP 分流与泄露体检直达
                Button {
                    onDismissPopover()
                    appState.openDashboard(section: .ipAudit)
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "checkmark.shield")
                            .font(.system(size: 9.5, weight: .semibold))
                        Text("体检")
                            .font(.system(size: 10.5, weight: .medium))
                            .lineLimit(1)
                    }
                    .foregroundStyle(DS.Glass.Ink.primary)
                    .liquidGlassTextShadow()
                    .padding(.horizontal, 7.5)
                    .frame(height: 26)
                    .liquidGlassControl(in: Capsule(style: .continuous))
                }
                .buttonStyle(.plain)
                .fixedSize()
                .dsPointingHand()
                .dsTooltip("打开 IP 纯净度、分流测试、DNS 与 WebRTC 泄露体检", id: "pop_qc_ipaudit")

                // 5. 断网智能排障医生 / 工具箱直达（独立订阅 diagnostics，避免主弹窗随 Ping 重排）
                PopoverQuickDoctorButton(
                    appState: appState,
                    diagnostics: appState.diagnostics,
                    onDismissPopover: onDismissPopover
                )
        }
        .frame(height: 26)
    }

    // MARK: - 6. 常驻底部 iStat 快捷图标栏（固定高度 24pt）

    private var footerQuickActionBar: some View {
        HStack(spacing: 5) {
            Text(verbatim: "始于 \(Fmt.shortStartTimeFormatter.string(from: appState.sinceDate))")
                .font(.system(size: 9.5, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(DS.Glass.Ink.secondary)
                .liquidGlassTextShadow()
                .lineLimit(1)

            Spacer(minLength: 4)

            HStack(spacing: 5) {
                PopoverIconActionButton(
                    id: "pop_ft_dashboard",
                        symbol: "macwindow",
                        tooltip: "打开主窗口"
                    ) {
                        onDismissPopover()
                        appState.openDashboard(section: .overview)
                    }

                    PopoverIconActionButton(
                        id: "pop_ft_report",
                        symbol: "doc.richtext",
                        tooltip: "生成 A4 流量报告"
                    ) {
                        onDismissPopover()
                        appState.openDashboard(section: .report)
                    }

                    PopoverFooterAIGuardButton(
                        appState: appState,
                        aiGuard: appState.aiGuard,
                        onDismissPopover: onDismissPopover
                    )

                    PopoverFooterRefreshButton(diagnostics: appState.diagnostics)

                    let moreItems: [DSAuroraMenuItem] = [
                        DSAuroraMenuItem(id: "snap", title: "复制网络诊断快照", icon: "doc.on.clipboard") {
                            _ = NetworkDiagnosticsService.copyDiagnosticSnapshotToClipboard(appState: appState)
                            triggerCopiedFeedback(tag: "ft_snap", durationNs: 1_400_000_000)
                        },
                        DSAuroraMenuItem(id: "ports", title: "查看本机监听端口", icon: "server.rack") {
                            onDismissPopover()
                            appState.connectionsViewMode = .listeningPorts
                            appState.openDashboard(section: .connections)
                        },
                        DSAuroraMenuItem(id: "sysnet", title: "打开系统网络设置…", icon: "network", isDividerBefore: true) {
                            onDismissPopover()
                            NetworkDiagnosticsService.openSystemNetworkSettings()
                        },
                        DSAuroraMenuItem(id: "term", title: "打开终端 (Terminal)…", icon: "apple.terminal") {
                            onDismissPopover()
                            NetworkDiagnosticsService.openTerminalApp()
                        }
                    ]

                    DSAuroraDropdownMenu(items: moreItems, width: 196, alignTrailing: true) { isOpen in
                        Image(systemName: copiedFieldTag == "ft_snap" ? "checkmark.circle.fill" : "ellipsis.circle")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(copiedFieldTag == "ft_snap" ? DS.Glass.Accent.emerald : DS.Glass.Ink.primary)
                            .frame(width: 26, height: 26)
                            .liquidGlassControl(
                                in: Circle(),
                                tint: isOpen ? DS.Glass.Accent.blue : .white,
                                tintOpacity: isOpen ? 0.24 : DS.Glass.ButtonWhiteTint.secondaryRest,
                                scaleOnInteract: false
                            )
                    }
                    .fixedSize()
                    .accessibilityLabel("更多网络快捷工具")
                    .dsTooltip(copiedFieldTag == "ft_snap" ? "已复制网络诊断快照" : "更多快捷工具", id: "pop_ft_more")

                    if confirmingQuitApp {
                        Button {
                            quitConfirmResetTask?.cancel()
                            quitConfirmResetTask = nil
                            NSApp.terminate(nil)
                        } label: {
                            Text("退出?")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 8)
                                .frame(height: 26)
                                .background(DS.Glass.Accent.coral, in: Capsule(style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .fixedSize()
                        .accessibilityLabel("再次点击确认退出 NetMeter")
                        .dsTooltip("再次点击退出 NetMeter（按 Esc 取消）", id: "pop_ft_quit_confirm")
                    } else {
                        PopoverIconActionButton(
                            id: "pop_ft_quit",
                            symbol: "power",
                            tooltip: "退出 NetMeter",
                            isDestructive: true
                        ) {
                            withAnimation(DS.Motion.hoverMicro) {
                                confirmingQuitApp = true
                            }
                            quitConfirmResetTask?.cancel()
                            quitConfirmResetTask = Task { @MainActor in
                                try? await Task.sleep(nanoseconds: 2_500_000_000)
                                guard !Task.isCancelled else { return }
                                withAnimation(DS.Motion.hoverMicro) {
                                    confirmingQuitApp = false
                                }
                            }
                        }
                    }
            }
        }
        .frame(height: 26)
    }
}

// MARK: - 独立订阅 LiveRateState 的高频局部子组件（隔离每 1~2s 采样更新，防止 2000 行主弹窗整体重算）

private struct PopoverHotspotGuardBanner: View {
    @ObservedObject var appState: AppState
    @ObservedObject var live: LiveRateState
    @Environment(\.colorScheme) private var colorScheme
    @State private var confirmingQuitProcess: String? = nil

    var body: some View {
        let hog = appState.hotspotHogCandidate
        let tint: Color = hog != nil ? DS.Colors.statusAnomaly : DS.Colors.statusNotice

        HStack(spacing: 6) {
            Image(systemName: "personalhotspot")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(tint)

            if let hog {
                let isConfirming = (confirmingQuitProcess == hog.process)
                Text(verbatim: "热点高流量：\(hog.displayName) \(Fmt.menuRate(hog.totalRate))")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(tint)
                    .lineLimit(1)
                Spacer(minLength: 2)
                if isConfirming {
                    Button {
                        confirmingQuitProcess = nil
                        _ = appState.quitProcessGracefully(hog)
                    } label: {
                        Text("确认退出")
                            .font(.system(size: 9.5, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6.5)
                            .padding(.vertical, 2)
                            .background(DS.Colors.statusAnomaly, in: Capsule())
                    }
                    .buttonStyle(.plain)

                    Button {
                        confirmingQuitProcess = nil
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 8.5, weight: .bold))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                } else {
                    Button {
                        confirmingQuitProcess = hog.process
                    } label: {
                        Text("退出")
                            .font(.system(size: 9.5, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6.5)
                            .padding(.vertical, 2)
                            .background(DS.Colors.statusAnomaly, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            } else {
                Text(verbatim: "个人热点 ↑\(Fmt.bytes(live.sessionUpBytes)) · ↓\(Fmt.bytes(live.sessionDownBytes))")
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .monospacedDigit()
                    .lineLimit(1)
                Spacer(minLength: 2)
                Button {
                    appState.resetCurrentSessionMeter()
                } label: {
                    Text("清零")
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(Color.primary.opacity(0.08), in: Capsule())
                }
                .buttonStyle(.plain)
                .dsTooltip("清零本次热点流量统计", id: "pop_hotspot_reset")
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 26)
        .background(
            (hog != nil ? DS.Glass.Accent.coral : DS.Glass.Accent.amber).opacity(0.13),
            in: RoundedRectangle(cornerRadius: DS.Glass.Radius.md, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: DS.Glass.Radius.md, style: .continuous)
                .strokeBorder((hog != nil ? DS.Glass.Accent.coral : DS.Glass.Accent.amber).opacity(0.32), lineWidth: 0.5)
        )
    }
}

private struct PopoverRealtimePanelView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var live: LiveRateState
    @Environment(\.dsBandwidthUnit) private var envUnit
    @Environment(\.dsPalette) private var envPalette
    private let initialHoveredPoint: RatePoint?

    init(
        appState: AppState,
        live: LiveRateState,
        initialHoveredPoint: RatePoint? = nil
    ) {
        self.appState = appState
        self.live = live
        self.initialHoveredPoint = initialHoveredPoint
    }

    private var chartScope: RateScopeMode {
        appState.settings.rateScope
    }

    private var displayedUpRate: Double {
        chartScope == .wanOnly ? live.wanUpRate : live.totalUpRate
    }

    private var displayedDownRate: Double {
        chartScope == .wanOnly ? live.wanDownRate : live.totalDownRate
    }

    private var last60sPoints: [RatePoint] {
        let cutoff = Date().addingTimeInterval(-62)
        let pts = Fmt.sliceRateHistory(live.rateHistory, since: cutoff)
        return pts.isEmpty ? Array(live.rateHistory.suffix(30)) : pts
    }

    private var peak60sRates: (up: Double, down: Double) {
        var maxU: Double = 0
        var maxD: Double = 0
        for pt in last60sPoints {
            let u = chartScope == .wanOnly ? pt.wanUpRate : pt.totalUpRate
            let d = chartScope == .wanOnly ? pt.wanDownRate : pt.totalDownRate
            if u > maxU { maxU = u }
            if d > maxD { maxD = d }
        }
        return (max(maxU, displayedUpRate), max(maxD, displayedDownRate))
    }

    var body: some View {
        let _ = envPalette
        let peaks = peak60sRates
        let isMirrored = appState.settings.chartStyle == .centeredBars

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("实时速率")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(DS.Glass.Ink.secondary)
                    .liquidGlassTextShadow()

                Spacer()

                LiquidGlassSegmentedControl(
                    selection: $appState.settings.chartStyle,
                    options: [
                        DSSegmentedOption(.centeredBars, "频谱", icon: "chart.bar.xaxis"),
                        DSSegmentedOption(.smoothArea, "曲线", icon: "waveform.path.ecg"),
                    ],
                    height: 22,
                    fontSize: 9.5,
                    horizontalPadding: 7
                )

                LiquidGlassSegmentedControl(
                    selection: $appState.settings.rateScope,
                    options: [
                        DSSegmentedOption(.wanOnly, "公网"),
                        DSSegmentedOption(.totalInterface, "全部"),
                    ],
                    height: 22,
                    fontSize: 9.5,
                    horizontalPadding: 7
                )
            }
            .frame(height: 22)

            HStack(spacing: DS.Space.sm) {
                rateHeroBlock(
                    label: "上传",
                    arrow: "arrow.up.circle.fill",
                    rate: displayedUpRate,
                    gradient: DS.Colors.uploadGradient,
                    accent: DS.Glass.Accent.upload
                )
                Rectangle()
                    .fill(DS.Glass.Border.hairlineDivider)
                    .frame(width: 0.5, height: 30)
                rateHeroBlock(
                    label: "下载",
                    arrow: "arrow.down.circle.fill",
                    rate: displayedDownRate,
                    gradient: DS.Colors.downloadChartGradient,
                    accent: DS.Glass.Accent.download
                )
            }
            .liquidGlassTextShadow()

            if isMirrored {
                DSCenteredMirroredRateChart(
                    points: last60sPoints,
                    windowSeconds: 60,
                    scope: chartScope,
                    slotCount: 72,
                    axisSide: .none,
                    showBottomTimeAxis: false,
                    externalHoveredPoint: initialHoveredPoint
                )
                .frame(height: 62)
            } else {
                smoothArea60sChart
                    .frame(height: 62)
            }

            HStack {
                Text(verbatim: "峰值上传 \(Fmt.menuRate(peaks.up, unit: envUnit))")
                    .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                    .monospacedDigit()
                    .lineLimit(1)
                    .foregroundStyle(DS.Glass.Accent.upload.opacity(0.95))
                Spacer(minLength: 4)
                Text(verbatim: "峰值下载 \(Fmt.menuRate(peaks.down, unit: envUnit))")
                    .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                    .monospacedDigit()
                    .lineLimit(1)
                    .foregroundStyle(DS.Glass.Accent.download.opacity(0.95))
            }
            .liquidGlassTextShadow()
            .frame(height: 13)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
    }

    private var smoothArea60sChart: some View {
        let endDate = last60sPoints.last?.date ?? Date()
        let startDate = endDate.addingTimeInterval(-60)

        return Chart {
            ForEach(last60sPoints) { pt in
                let downVal = max(0, chartScope == .wanOnly ? pt.wanDownRate : pt.totalDownRate)
                let upVal = max(0, chartScope == .wanOnly ? pt.wanUpRate : pt.totalUpRate)

                AreaMark(x: .value("时间", pt.date), y: .value("速率", downVal), series: .value("方向", "下载"))
                    .interpolationMethod(.monotone)
                    .foregroundStyle(DS.Colors.downloadAreaGradient)

                LineMark(x: .value("时间", pt.date), y: .value("速率", downVal), series: .value("方向", "下载"))
                    .interpolationMethod(.monotone)
                    .lineStyle(StrokeStyle(lineWidth: 1.5))
                    .foregroundStyle(DS.Colors.download)

                AreaMark(x: .value("时间", pt.date), y: .value("速率", upVal), series: .value("方向", "上传"))
                    .interpolationMethod(.monotone)
                    .foregroundStyle(DS.Colors.uploadAreaGradient)

                LineMark(x: .value("时间", pt.date), y: .value("速率", upVal), series: .value("方向", "上传"))
                    .interpolationMethod(.monotone)
                    .lineStyle(StrokeStyle(lineWidth: 1.5))
                    .foregroundStyle(DS.Colors.upload)
            }
        }
        .chartXScale(domain: startDate...endDate)
        .chartYScale(domain: .automatic(includesZero: true))
        .chartXAxis(.hidden)
        .chartYAxis(.hidden)
        .chartLegend(.hidden)
        .chartOverlay { proxy in
            PopoverSmoothHoverOverlay(
                points: last60sPoints,
                chartScope: chartScope,
                unit: envUnit,
                proxy: proxy,
                initialHoveredPoint: initialHoveredPoint
            )
        }
    }

    private struct PopoverSmoothHoverOverlay: View {
        let points: [RatePoint]
        let chartScope: RateScopeMode
        let unit: BandwidthUnitFormat
        let proxy: ChartProxy
        @State private var hoveredRatePoint: RatePoint?

        init(
            points: [RatePoint],
            chartScope: RateScopeMode,
            unit: BandwidthUnitFormat,
            proxy: ChartProxy,
            initialHoveredPoint: RatePoint?
        ) {
            self.points = points
            self.chartScope = chartScope
            self.unit = unit
            self.proxy = proxy
            self._hoveredRatePoint = State(initialValue: initialHoveredPoint)
        }

        var body: some View {
            GeometryReader { geo in
                ZStack(alignment: .topLeading) {
                    Rectangle()
                        .fill(Color.clear)
                        .contentShape(Rectangle())
                        .onContinuousHover { phase in
                            switch phase {
                            case .active(let loc):
                                var nextPt: RatePoint? = nil
                                if let plotFrame = proxy.plotFrame {
                                    let plotRect = geo[plotFrame]
                                    let x = loc.x - plotRect.origin.x
                                    if x >= -4 && x <= plotRect.width + 4,
                                       let date: Date = proxy.value(atX: min(max(0, x), plotRect.width)) {
                                        nextPt = points.min(by: {
                                            abs($0.date.timeIntervalSince(date)) < abs($1.date.timeIntervalSince(date))
                                        })
                                    }
                                }
                                if hoveredRatePoint?.id != nextPt?.id {
                                    hoveredRatePoint = nextPt
                                }
                            case .ended:
                                if hoveredRatePoint != nil {
                                    hoveredRatePoint = nil
                                }
                            }
                        }

                    if let hp = hoveredRatePoint, let plotFrame = proxy.plotFrame {
                        let plotRect = geo[plotFrame]
                        let hUp = chartScope == .wanOnly ? hp.wanUpRate : hp.totalUpRate
                        let hDown = chartScope == .wanOnly ? hp.wanDownRate : hp.totalDownRate
                        let anchorX = proxy.position(forX: hp.date) ?? (plotRect.width / 2)
                        DSPlotFloatingTooltip(
                            plotRect: plotRect,
                            anchorX: anchorX,
                            chipWidth: DSChartTooltipChip.Style.regular.totalWidth,
                            chipHeight: DSChartTooltipChip.Style.regular.height
                        ) {
                            DSChartTooltipChip(
                                title: Fmt.timeHMSFormatter.string(from: hp.date),
                                uploadText: Fmt.menuRate(hUp, unit: unit),
                                downloadText: Fmt.menuRate(hDown, unit: unit),
                                style: .regular
                            )
                        }
                    }
                }
            }
        }
    }

    private func rateHeroBlock(
        label: String,
        arrow: String,
        rate: Double,
        gradient: LinearGradient,
        accent: Color
    ) -> some View {
        let secondaryRateText = appState.settings.bandwidthUnit == .bytesPerSec
            ? Fmt.mbps(rate)
            : Fmt.rate(rate, useBits: false)

        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Image(systemName: arrow)
                    .font(.system(size: 10))
                    .foregroundStyle(gradient)
                Text(verbatim: label)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 2)
                Text(verbatim: secondaryRateText)
                    .font(.system(size: 9, design: .monospaced))
                    .monospacedDigit()
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .foregroundStyle(.tertiary)
            }
            .frame(height: 13)
            DSMetricRateText(bytesPerSec: rate, size: 17.5, color: accent)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct PopoverLiveProcessRowsList: View {
    @ObservedObject var appState: AppState
    @ObservedObject var live: LiveRateState
    let sortMode: PopoverProcessSortMode
    let topCount: Int
    let onDismissPopover: () -> Void

    var body: some View {
        VStack(spacing: 2.5) {
            ForEach(0..<topCount, id: \.self) { slot in
                if sortMode == .liveRate {
                    if slot < live.liveTopProcesses.count {
                        let item = live.liveTopProcesses[slot]
                        let isIdleStandby = item.totalRate < 0.5
                        compactDualMetricProcessRow(
                            rawProcess: item.process,
                            displayName: item.displayName,
                            bundleId: item.bundleId,
                            path: item.path,
                            isProxied: item.isProxied,
                            upText: "↑\(Fmt.menuRate(item.upRate))",
                            downText: "↓\(Fmt.menuRate(item.downRate))",
                            isStandbyZero: isIdleStandby
                        )
                    } else {
                        emptyProcessPlaceholderRow(emptyHint: slot == 0 ? "当前无活跃网络传输" : nil)
                    }
                } else {
                    if slot < appState.topWanUploadApps.count {
                        let app = appState.topWanUploadApps[slot]
                        compactDualMetricProcessRow(
                            rawProcess: app.process,
                            displayName: app.displayName,
                            bundleId: app.bundleId,
                            path: app.path,
                            isProxied: app.isProxiedEstimate,
                            upText: "↑\(Fmt.bytes(app.wanUp))",
                            downText: "↓\(Fmt.bytes(app.wanDown))",
                            isStandbyZero: false
                        )
                    } else {
                        emptyProcessPlaceholderRow(emptyHint: slot == 0 ? "今日暂无公网流量记录" : nil)
                    }
                }
            }
        }
    }

    private func compactDualMetricProcessRow(
        rawProcess: String,
        displayName: String,
        bundleId: String,
        path: String,
        isProxied: Bool,
        upText: String,
        downText: String,
        isStandbyZero: Bool
    ) -> some View {
        Button {
            onDismissPopover()
            appState.openDashboard(section: .apps, focusProcess: rawProcess)
        } label: {
            HStack(spacing: 5) {
                Image(nsImage: AppResolver.shared.icon(rawName: rawProcess, bundleId: bundleId, path: path))
                    .resizable()
                    .frame(width: 15, height: 15)

                Text(verbatim: displayName)
                    .font(.system(size: 10.5, weight: isStandbyZero ? .regular : .medium))
                    .foregroundStyle(isStandbyZero ? Color.primary.opacity(0.82) : Color.primary)
                    .lineLimit(1)

                if appState.firstSeenUploadAppNames.contains(displayName) {
                    Text("新活跃")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(DS.Colors.statusNotice)
                        .padding(.horizontal, 3.5)
                        .padding(.vertical, 0.5)
                        .background(DS.Colors.statusNotice.opacity(0.14), in: Capsule())
                        .fixedSize()
                }

                if isProxied {
                    Text("代理")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(DS.Colors.download)
                        .padding(.horizontal, 3.5)
                        .padding(.vertical, 0.5)
                        .background(DS.Colors.download.opacity(0.13), in: Capsule())
                        .fixedSize()
                }

                Spacer(minLength: 2)

                Text(verbatim: upText)
                    .font(.system(size: 9.5, weight: isStandbyZero ? .regular : .semibold, design: .monospaced))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .foregroundStyle(isStandbyZero ? Color.secondary.opacity(0.68) : DS.Colors.upload)
                    .frame(width: 62, alignment: .trailing)

                Text(verbatim: downText)
                    .font(.system(size: 9.5, weight: isStandbyZero ? .regular : .medium, design: .monospaced))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .foregroundStyle(isStandbyZero ? Color.secondary.opacity(0.68) : DS.Colors.download)
                    .frame(width: 62, alignment: .trailing)
            }
            .frame(height: 18)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .dsPointingHand()
    }

    private func emptyProcessPlaceholderRow(emptyHint: String?) -> some View {
        HStack {
            if let emptyHint {
                Text(verbatim: emptyHint)
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
            } else {
                RoundedRectangle(cornerRadius: 2)
                    .fill(Color.primary.opacity(0.035))
                    .frame(width: 56, height: 5)
            }
            Spacer()
        }
        .frame(height: 18)
    }
}

/// 弹窗精致图标动作按钮：即时悬停高亮底色 + 图标提亮（退出按钮悬停变警示红）+ 零延迟自定义浮动提示胶囊
private struct PopoverIconActionButton: View {
    let id: String
    let symbol: String
    let tooltip: String
    var preferredEdge: DSTooltipPreferredEdge = .top
    var size: CGSize = CGSize(width: 26, height: 26)
    var baseTint: Color = DS.Glass.Ink.primary
    var isDestructive: Bool = false
    let action: () -> Void

    @State private var isHovered: Bool = false

    var body: some View {
        let fg: Color = {
            if isHovered {
                return isDestructive ? DS.Glass.Accent.coral : DS.Glass.Ink.primary
            }
            return baseTint
        }()

        let tintColor: Color = (isHovered && isDestructive) ? DS.Glass.Accent.coral : .white
        let tintOpacity: Double = (isHovered && isDestructive) ? 0.22 : DS.Glass.ButtonWhiteTint.secondaryRest

        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(fg)
                .frame(width: size.width, height: size.height)
                .liquidGlassControl(
                    in: Circle(),
                    tint: tintColor,
                    tintOpacity: tintOpacity,
                    isHovered: isHovered
                )
        }
        .buttonStyle(.plain)
        .dsPointingHand()
        .accessibilityLabel(tooltip)
        .onHover { hovering in
            withAnimation(DS.Motion.hoverMicro) {
                isHovered = hovering
            }
        }
        .dsTooltip(tooltip, id: id, preferredEdge: preferredEdge)
    }
}

// MARK: - 独立订阅 NetworkDiagnosticsService 的局部子视图（彻底隔离 2s Ping 心跳与硬件刷新，避免整棵 PopoverView 重绘）

private struct PopoverNetworkAndIPCardView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var diagnostics: NetworkDiagnosticsService
    @ObservedObject var hoverCoordinator: InterfaceHoverCoordinator
    @Binding var showAllIPsOverlay: Bool
    @Binding var copiedFieldTag: String?
    var onTriggerCopiedFeedback: (String) -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let hw = diagnostics.hardwareStatus
        let masked = appState.settings.maskPublicIPs
        let pingMs = diagnostics.latestPingMs
        let isPingReady = (pingMs != nil || diagnostics.pingTimedOut)
        let pingLevel: InsightLevel = {
            guard let ms = pingMs else { return diagnostics.pingTimedOut ? .anomaly : .normal }
            if ms < 50 { return .normal }
            if ms <= 150 { return .notice }
            return .anomaly
        }()
        let maskedWiFiSummary: String = {
            guard masked else { return hw.wifiSummary }
            var out = hw.wifiSummary
            let ssid = appState.networkSummary.ssid
            if !ssid.isEmpty && out.contains(ssid) {
                out = out.replacingOccurrences(of: ssid, with: Fmt.maskSSID(ssid, masked: true))
            }
            return Fmt.maskIP(out, masked: true)
        }()

        LiquidGlassInsetCard(cornerRadius: DS.Glass.Radius.lg, padding: 8) {
            VStack(alignment: .leading, spacing: 3.5) {
                interfaceHoverableRow(
                    kind: .wifi,
                    symbol: "wifi",
                    title: "Wi‑Fi",
                    summary: maskedWiFiSummary,
                    isConnected: hw.wifiConnected
                )

                interfaceHoverableRow(
                    kind: .ethernet,
                    symbol: "cable.connector.horizontal",
                    title: "以太网",
                    summary: Fmt.maskIP(hw.ethernetSummary, masked: masked),
                    isConnected: hw.ethernetConnected
                )

                LiquidGlassHairlineDivider(horizontalInset: 4)

                VStack(spacing: 4) {
                    HStack(spacing: 4) {
                        Text("直连公网")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(DS.Glass.Ink.secondary)
                        Button {
                            appState.settings.maskPublicIPs.toggle()
                        } label: {
                            Image(systemName: masked ? "eye.slash" : "eye")
                                .font(.system(size: 9.5))
                                .foregroundStyle(DS.Glass.Ink.secondary)
                        }
                        .buttonStyle(.plain)
                        .dsPointingHand()
                        .accessibilityLabel(masked ? "显示完整 IP 地址" : "隐藏部分 IP 地址")
                        .dsTooltip(masked ? "显示完整 IP 地址" : "隐藏部分 IP 段防截图泄露", id: "pop_ip_mask")

                        if let badge = diagnostics.directGeoBadge, !badge.displayText.isEmpty {
                            Text(verbatim: badge.displayText)
                                .font(.system(size: 8.5, weight: .medium))
                                .lineLimit(1)
                                .foregroundStyle(DS.Glass.Ink.secondary)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Color.white.opacity(0.08), in: Capsule())
                        }

                        if !diagnostics.directPublicIPv6.isEmpty {
                            LiquidGlassMicroBadge(text: "+v6", tint: DS.Glass.Accent.amber, fontSize: 8)
                        }

                        Spacer(minLength: 3)
                        copyableIPButton(rawIP: diagnostics.directPublicIP, tag: "direct", accent: DS.Glass.Accent.amber)
                    }
                    .frame(height: 16)

                    HStack(spacing: 4) {
                        Text("代理出口")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(DS.Glass.Ink.secondary)
                        if let modeTag = diagnostics.detectedProxyModeLabel {
                            LiquidGlassMicroBadge(text: modeTag, tint: DS.Glass.Accent.blue, fontSize: 8)
                        }
                        if let badge = diagnostics.proxyGeoBadge, !badge.displayText.isEmpty {
                            Text(verbatim: badge.displayText)
                                .font(.system(size: 8.5, weight: .medium))
                                .lineLimit(1)
                                .foregroundStyle(DS.Glass.Ink.secondary)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Color.white.opacity(0.08), in: Capsule())
                        }
                        Spacer(minLength: 3)
                        copyableIPButton(rawIP: diagnostics.proxyPublicIP, tag: "proxy", accent: DS.Glass.Accent.blue)
                    }
                    .frame(height: 16)

                    HStack(spacing: 4) {
                        Text("本机地址")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(DS.Glass.Ink.secondary)

                        let totalLocalCount = diagnostics.localAddresses.count
                        let isLocalHovered = (hoverCoordinator.activeAnchor == .localAddresses)
                        Button {
                            hoverCoordinator.toggleTrigger(anchor: .localAddresses, target: .localAddresses)
                        } label: {
                            LiquidGlassMicroBadge(
                                text: totalLocalCount > 1 ? "共 \(totalLocalCount) 个 ▸" : "双栈明细",
                                tint: isLocalHovered ? DS.Glass.Accent.cyan : DS.Glass.Accent.blue,
                                fontSize: 8.5
                            )
                        }
                        .buttonStyle(.plain)
                        .dsPointingHand()
                        .background(anchorGeometryTracker(.localAddresses))
                        .onHover { hovering in
                            hoverCoordinator.setTriggerHover(anchor: .localAddresses, target: .localAddresses, hovering: hovering)
                        }

                        Spacer(minLength: 3)
                        copyableIPButton(rawIP: appState.networkSummary.localIP, tag: "lan", accent: DS.Glass.Ink.primary)
                    }
                    .frame(height: 16)
                }

                LiquidGlassHairlineDivider(horizontalInset: 4)

                let isPingHovered = (hoverCoordinator.activeAnchor == .pingRow)
                let pingTargetShown = Fmt.maskIP(diagnostics.activePingDisplayTarget, masked: masked)
                HStack(spacing: 4) {
                    if isPingReady {
                        DSStatusDot(level: pingLevel, size: 6.5)
                    } else {
                        Circle()
                            .fill(Color.secondary.opacity(0.42))
                            .frame(width: 6.5, height: 6.5)
                    }
                    Button {
                        cyclePingPreset()
                    } label: {
                        HStack(spacing: 3) {
                            Text(verbatim: pingTargetShown)
                                .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                                .monospacedDigit()
                                .lineLimit(1)
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.system(size: 7.5, weight: .semibold))
                        }
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(Color.primary.opacity(0.065), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .dsPointingHand()
                    .accessibilityLabel("切换延迟探测目标，当前 \(pingTargetShown)")

                    Button {
                        hoverCoordinator.toggleTrigger(anchor: .pingRow, target: .linkHealth)
                    } label: {
                        HStack(spacing: 4) {
                            Spacer(minLength: 2)

                            if diagnostics.packetLossPercent > 0 {
                                Text(String(format: "丢%.0f%%", diagnostics.packetLossPercent))
                                    .font(.system(size: 8.5, weight: .semibold, design: .monospaced))
                                    .monospacedDigit()
                                    .foregroundStyle(DS.Colors.statusAnomaly)
                                    .fixedSize()
                            } else if let j = diagnostics.jitterMs {
                                Text(String(format: "±%.0f", j))
                                    .font(.system(size: 8.5, design: .monospaced))
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                                    .fixedSize()
                            }

                            Text(verbatim: pingLatencyText(pingMs: pingMs, timedOut: diagnostics.pingTimedOut))
                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                .monospacedDigit()
                                .lineLimit(1)
                                .foregroundStyle(isPingReady ? pingLevel.color : Color.secondary)
                                .frame(minWidth: 40, alignment: .trailing)

                            pingSparkBars(history: diagnostics.pingHistoryMs)
                                .frame(width: 44, height: 12)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .dsPointingHand()
                    .accessibilityLabel("网络质量与测速详情，当前延迟 \(pingLatencyText(pingMs: pingMs, timedOut: diagnostics.pingTimedOut))")
                }
                .padding(.horizontal, 5)
                .frame(height: 18)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(isPingHovered ? DS.Colors.download.opacity(colorScheme == .dark ? 0.14 : 0.09) : Color.clear)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(isPingHovered ? DS.Colors.download.opacity(0.75) : Color.clear, lineWidth: 1)
                )
                .padding(.horizontal, -3)
                .background(anchorGeometryTracker(.pingRow))
                .contentShape(Rectangle())
                .onHover { hovering in
                    hoverCoordinator.setTriggerHover(anchor: .pingRow, target: .linkHealth, hovering: hovering)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    private func anchorGeometryTracker(_ anchor: PopoverHoverAnchor) -> some View {
        GeometryReader { geo in
            let midY = geo.frame(in: .named("popoverTooltipSpace")).midY
            Color.clear
                .onAppear {
                    hoverCoordinator.recordAnchorMidY(midY, for: anchor)
                }
                .onChange(of: midY) { _, newValue in
                    hoverCoordinator.recordAnchorMidY(newValue, for: anchor)
                }
        }
    }

    private func interfaceHoverableRow(
        kind: HoveredInterfaceKind,
        symbol: String,
        title: String,
        summary: String,
        isConnected: Bool
    ) -> some View {
        let anchor: PopoverHoverAnchor = (kind == .wifi) ? .wifiRow : .ethernetRow
        let isActive = (hoverCoordinator.activeAnchor == anchor)

        return Button {
            hoverCoordinator.toggleTrigger(anchor: anchor, target: .interface(kind))
        } label: {
            HStack(spacing: 5) {
                Image(systemName: symbol)
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(isActive ? DS.Colors.download : (isConnected ? DS.Colors.statusNormal : Color.secondary))
                    .frame(width: 13)
                Text(verbatim: title)
                    .font(.system(size: 10, weight: isActive ? .semibold : .medium))
                    .foregroundStyle(isActive ? .primary : .secondary)
                Spacer(minLength: 4)
                Text(verbatim: summary)
                    .font(.system(size: 10, design: .monospaced))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .foregroundStyle(isConnected ? .primary : .tertiary)
            }
            .padding(.horizontal, 5)
            .frame(height: 19)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(isActive ? DS.Colors.download.opacity(colorScheme == .dark ? 0.14 : 0.09) : Color.clear)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(isActive ? DS.Colors.download.opacity(0.75) : Color.clear, lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .dsPointingHand()
        .accessibilityLabel("\(title) \(summary)，点击展开接口详情")
        .padding(.horizontal, -3)
        .background(anchorGeometryTracker(anchor))
        .onHover { hovering in
            hoverCoordinator.setTriggerHover(anchor: anchor, target: .interface(kind), hovering: hovering)
        }
    }

    private func copyableIPButton(rawIP: String, tag: String, accent: Color) -> some View {
        let isCopied = (copiedFieldTag == tag)
        let canCopy = !rawIP.isEmpty && rawIP != "—" && !rawIP.contains("中") && !rawIP.contains("未开启") && !rawIP.contains("失败") && !rawIP.contains("超时")
        let shown = isCopied ? "已复制 ✓" : Fmt.maskIP(rawIP, masked: appState.settings.maskPublicIPs)

        return Button {
            guard canCopy else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(rawIP, forType: .string)
            onTriggerCopiedFeedback(tag)
        } label: {
            Text(verbatim: shown)
                .font(.system(size: 10, weight: isCopied ? .semibold : .medium, design: .monospaced))
                .monospacedDigit()
                .lineLimit(1)
                .foregroundStyle(isCopied ? DS.Colors.statusNormal : (canCopy ? accent : Color.secondary))
        }
        .buttonStyle(.plain)
        .dsPointingHand(canCopy)
        .dsTooltip(canCopy ? "点击复制真实地址" : "", id: "pop_ip_\(tag)")
    }

    private func cyclePingPreset() {
        switch appState.settings.pingPreset {
        case .gateway:
            appState.settings.pingPreset = .aliDNS
        case .aliDNS:
            appState.settings.pingPreset = .custom
        case .custom:
            appState.settings.pingPreset = .gateway
        }
    }

    private func pingLatencyText(pingMs: Double?, timedOut: Bool) -> String {
        if let ms = pingMs {
            return ms < 10 ? String(format: "%.1fms", ms) : String(format: "%.0fms", ms)
        }
        return timedOut ? "超时" : "—"
    }

    private func pingSparkBars(history: [Double?]) -> some View {
        let validMax = max(60.0, history.compactMap { $0 }.max() ?? 60.0)
        return HStack(alignment: .bottom, spacing: 1.8) {
            ForEach(0..<12, id: \.self) { idx in
                let item = idx < history.count ? history[idx] : nil
                if let ms = item {
                    let ratio = min(1.0, max(0.18, ms / validMax))
                    let barColor: Color = ms < 50 ? DS.Colors.statusNormal : (ms <= 150 ? DS.Colors.statusNotice : DS.Colors.statusAnomaly)
                    RoundedRectangle(cornerRadius: 1)
                        .fill(barColor)
                        .frame(width: 2.2, height: max(2.2, CGFloat(ratio) * 12.0))
                } else {
                    RoundedRectangle(cornerRadius: 1)
                        .fill(Color.primary.opacity(0.12))
                        .frame(width: 2.2, height: 2.2)
                }
            }
        }
    }
}

private struct PopoverAllIPsFloatingCardView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var diagnostics: NetworkDiagnosticsService
    let maxHeight: CGFloat
    @Binding var showAllIPsOverlay: Bool
    @Binding var copiedFieldTag: String?
    var onTriggerCopiedFeedback: (String) -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let masked = appState.settings.maskPublicIPs

        let innerContent = VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "network.badge.shield.half.filled")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(DS.Colors.download)
                Text("外网双栈出口 & 本机全部网卡地址")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Spacer(minLength: 4)

                Button {
                    appState.settings.maskPublicIPs.toggle()
                } label: {
                    Image(systemName: masked ? "eye.slash" : "eye")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .frame(width: 20, height: 18)
                        .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(masked ? "显示完整 IP 地址" : "隐藏部分 IP 地址")

                Button {
                    withAnimation(DS.Motion.hoverMicro) {
                        showAllIPsOverlay = false
                    }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 20, height: 18)
                        .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭地址明细面板")
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("公网双栈出口（点击任一行立即复制）")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.secondary)

                detailIPCopyRow(
                    badgeTitle: "直连宽带 IPv4",
                    badgeTint: DS.Colors.upload,
                    geoText: diagnostics.directGeoBadge?.displayText ?? "",
                    rawIP: diagnostics.directPublicIP,
                    tag: "ov_direct_v4"
                )

                if !diagnostics.directPublicIPv6.isEmpty {
                    detailIPCopyRow(
                        badgeTitle: "直连宽带 IPv6",
                        badgeTint: DS.Colors.upload,
                        geoText: diagnostics.directGeoBadgeV6?.displayText ?? "🇨🇳 IPv6",
                        rawIP: diagnostics.directPublicIPv6,
                        tag: "ov_direct_v6"
                    )
                }

                detailIPCopyRow(
                    badgeTitle: diagnostics.detectedProxyModeLabel != nil ? "代理出口 IPv4 (\(diagnostics.detectedProxyModeLabel!))" : "代理出口 IPv4",
                    badgeTint: DS.Colors.download,
                    geoText: diagnostics.proxyGeoBadge?.displayText ?? "",
                    rawIP: diagnostics.proxyPublicIP,
                    tag: "ov_proxy_v4"
                )

                if !diagnostics.proxyPublicIPv6.isEmpty {
                    detailIPCopyRow(
                        badgeTitle: "代理出口 IPv6",
                        badgeTint: DS.Colors.download,
                        geoText: diagnostics.proxyGeoBadgeV6?.displayText ?? "",
                        rawIP: diagnostics.proxyPublicIPv6,
                        tag: "ov_proxy_v6"
                    )
                }
            }

            Divider().opacity(0.6)

            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: "本机物理网卡地址（共 \(diagnostics.localAddresses.count) 个）")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.secondary)

                if diagnostics.localAddresses.isEmpty {
                    Text("未检测到活动物理网卡地址")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                } else {
                    ForEach(diagnostics.localAddresses) { item in
                        detailIPCopyRow(
                            badgeTitle: "\(item.interfaceLabel) · \(item.kindBadge)",
                            badgeTint: item.isPublic ? DS.Colors.statusNormal : (item.isIPv6 ? DS.Colors.lan : .secondary),
                            geoText: item.flag,
                            rawIP: item.address,
                            tag: "ov_loc_\(item.id)"
                        )
                    }
                }
            }
        }
        .padding(DS.Space.sm)

        ViewThatFits(in: .vertical) {
            ipOverlayShell {
                innerContent
                    .fixedSize(horizontal: false, vertical: true)
            }
            ipOverlayShell {
                ScrollView(.vertical, showsIndicators: true) {
                    innerContent
                }
                .frame(maxHeight: maxHeight)
            }
        }
        .frame(maxHeight: maxHeight, alignment: .top)
    }

    private func ipOverlayShell<Body: View>(@ViewBuilder _ content: () -> Body) -> some View {
        content()
            .background {
                ZStack {
                    RoundedRectangle(cornerRadius: DS.Radius.card, style: .continuous)
                        .fill(.ultraThickMaterial)
                    RoundedRectangle(cornerRadius: DS.Radius.card, style: .continuous)
                        .fill(DS.Colors.floatingPopoverSurface(colorScheme))
                }
            }
            .overlay(
                RoundedRectangle(cornerRadius: DS.Radius.card, style: .continuous)
                    .strokeBorder(DS.Colors.download.opacity(colorScheme == .dark ? 0.36 : 0.26), lineWidth: 1)
            )
            .shadow(
                color: Color.black.opacity(colorScheme == .dark ? 0.48 : 0.18),
                radius: 14,
                x: 0,
                y: 8
            )
    }

    private func detailIPCopyRow(
        badgeTitle: String,
        badgeTint: Color,
        geoText: String,
        rawIP: String,
        tag: String
    ) -> some View {
        let isCopied = (copiedFieldTag == tag)
        let canCopy = !rawIP.isEmpty && rawIP != "—" && !rawIP.contains("中") && !rawIP.contains("未开启") && !rawIP.contains("失败") && !rawIP.contains("超时")
        let displayIP = isCopied ? "已复制 ✓" : Fmt.maskIP(rawIP, masked: appState.settings.maskPublicIPs)

        return Button {
            guard canCopy else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(rawIP, forType: .string)
            onTriggerCopiedFeedback(tag)
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(verbatim: badgeTitle)
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(badgeTint)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(badgeTint.opacity(0.13), in: Capsule())
                        .lineLimit(1)

                    if !geoText.isEmpty {
                        Text(verbatim: geoText)
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 2)

                    if canCopy && !isCopied {
                        Image(systemName: "doc.on.doc")
                            .font(.system(size: 8.5))
                            .foregroundStyle(.tertiary)
                    }
                }

                Text(verbatim: displayIP)
                    .font(.system(size: 10.5, weight: isCopied ? .semibold : .medium, design: .monospaced))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.72)
                    .foregroundStyle(isCopied ? DS.Colors.statusNormal : (canCopy ? .primary : .secondary))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 4.5)
            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .dsPointingHand(canCopy)
    }
}

private struct PopoverQuickDoctorButton: View {
    @ObservedObject var appState: AppState
    @ObservedObject var diagnostics: NetworkDiagnosticsService
    let onDismissPopover: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let hasNetTrouble = diagnostics.pingTimedOut
            || (!diagnostics.hardwareStatus.wifiConnected && !diagnostics.hardwareStatus.ethernetConnected)

        Button {
            onDismissPopover()
            appState.requestedToolboxTab = .doctor
            appState.openDashboard(section: .toolbox)
        } label: {
            HStack(spacing: 3) {
                Image(systemName: hasNetTrouble ? "stethoscope" : "wrench.and.screwdriver")
                    .font(.system(size: 9.5, weight: .semibold))
                Text(hasNetTrouble ? "排障" : "工具")
                    .font(.system(size: 10.5, weight: hasNetTrouble ? .semibold : .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(hasNetTrouble ? DS.Glass.Accent.coral : DS.Glass.Ink.primary)
            .liquidGlassTextShadow()
            .padding(.horizontal, 7.5)
            .frame(height: 26)
            .liquidGlassControl(
                in: Capsule(style: .continuous),
                tint: hasNetTrouble ? DS.Glass.Accent.coral : .white,
                tintOpacity: hasNetTrouble ? 0.24 : DS.Glass.ButtonWhiteTint.secondaryRest
            )
        }
        .buttonStyle(.plain)
        .fixedSize()
        .dsPointingHand()
        .dsTooltip("打开 7 层断网智能排障医生与全能网络工具箱", id: "pop_qc_toolbox")
    }
}

private struct PopoverFooterRefreshButton: View {
    @ObservedObject var diagnostics: NetworkDiagnosticsService

    var body: some View {
        PopoverIconActionButton(
            id: "pop_ft_refresh",
            symbol: "arrow.clockwise",
            tooltip: "刷新公网出口与硬件状态",
            baseTint: diagnostics.isRefreshingIPs ? DS.Glass.Accent.blue : DS.Glass.Ink.primary
        ) {
            diagnostics.refreshNetworkAndIPs(force: true)
        }
    }
}


private struct PopoverFooterAIGuardButton: View {
    let appState: AppState
    @ObservedObject var aiGuard: AIGuardService
    let onDismissPopover: () -> Void

    var body: some View {
        let hasDanger = aiGuard.activeDangerBanner != nil
        let tint: Color = hasDanger
            ? DS.Glass.Accent.coral
            : (aiGuard.isShieldEnabled ? DS.Glass.Accent.emerald : DS.Glass.Ink.primary)

        PopoverIconActionButton(
            id: "pop_ft_aiguard",
            symbol: "brain.head.profile",
            tooltip: hasDanger ? "AI 出口保护发现风险，点击查看" : "打开 AI 出口保护",
            baseTint: tint
        ) {
            onDismissPopover()
            appState.openDashboard(section: .aiGuard)
        }
    }
}
