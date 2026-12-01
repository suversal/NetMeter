import AppKit
import Charts
import SwiftUI

/// v3.5 Popover 精修（融合 iStat Menus 网络监控与 NetMeter 运营商上行对账）：
/// 常驻上半区（单行头部 + 悬停即刻弹出完整详情的 A1 摘要条 + 60s 居中镜像频谱/平滑面积图 + 峰值速率行）
/// + 零位移固定高度双页签下半区（① 网络与实时：多网卡状态 / 直连与代理双出口 IP 复制与打码 / 实时 PING / 实时与今日进程排行；② 流量对账：今日公网↑↓ / 局域网未归类 / 计费周期 / Top 5 应用）
/// + 常驻底部 iStat 快捷图标栏
struct PopoverView: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var diagnostics: NetworkDiagnosticsService
    @ObservedObject private var networkControl: NetworkControlService
    @ObservedObject var hoverCoordinator: InterfaceHoverCoordinator
    var onDismissPopover: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var showUnclassifiedPopover = false
    @State private var hoveredRatePoint: RatePoint?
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
    @State private var lowerSectionTopY: CGFloat = 236
    @State private var topCountAnchorMaxY: CGFloat = 418
    @State private var reconcileTopDirection: ReconcileTopDirection = .upload

    private let networkCardFixedHeight: CGFloat = 152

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
        self._diagnostics = ObservedObject(wrappedValue: appState.diagnostics)
        self._networkControl = ObservedObject(wrappedValue: appState.networkControl)
        _hoverCoordinator = ObservedObject(wrappedValue: hoverCoordinator ?? InterfaceHoverCoordinator())
        self.onDismissPopover = onDismissPopover
        _hoveredRatePoint = State(initialValue: initialHoveredPoint)
        _isInsightHovered = State(initialValue: initialInsightHovered)
    }

    var body: some View {
        let metrics = lowerMetrics

        DSInstantTooltipHost(coordinateSpaceName: "popoverTooltipSpace") {
            VStack(spacing: 7) {
                lightHeaderRow

                if let dead = networkControl.deadProxyAlert {
                    popoverDeadProxyBanner(dead)
                }

                if appState.isHotspotActive && appState.settings.hotspotGuardEnabled {
                    PopoverHotspotGuardBanner(appState: appState, live: appState.live)
                }

                if !appState.nettopAvailable {
                    degradedBanner
                }

                insightSentenceStrip
                PopoverRealtimePanelView(
                    appState: appState,
                    live: appState.live,
                    hoveredRatePoint: $hoveredRatePoint
                )
                middleTabSwitcher

                ZStack(alignment: .top) {
                    if appState.settings.popoverSelectedTab == .liveNetwork {
                        liveNetworkTabContent(metrics: metrics)
                    } else {
                        reconcileTabContent(metrics: metrics)
                    }
                }
                .frame(height: metrics.lowerHeight, alignment: .top)
                .background(
                    GeometryReader { geo in
                        let minY = geo.frame(in: .named("popoverTooltipSpace")).minY
                        Color.clear
                            .onAppear { if minY > 0 { lowerSectionTopY = minY } }
                            .onChange(of: minY) { _, v in if v > 0 && abs(lowerSectionTopY - v) > 0.5 { lowerSectionTopY = v } }
                    }
                )

                popoverQuickControlBar
                footerQuickActionBar
            }
            .padding(DS.Space.sm)
            .frame(width: 360)
            .fixedSize(horizontal: false, vertical: true)
            .background(.ultraThinMaterial)
            .overlay(alignment: .topLeading) {
                if isInsightHovered {
                    GeometryReader { geo in
                        let topOffset: CGFloat = appState.nettopAvailable
                            ? (DS.Space.sm + 24 + 7 + 42 + 4)
                            : (DS.Space.sm + 24 + 7 + 26 + 7 + 42 + 4)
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
                    .transition(.opacity)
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
                                    withAnimation(.easeOut(duration: 0.12)) {
                                        showAllIPsOverlay = false
                                    }
                                }

                            allIPsFloatingCard(maxHeight: maxCardH)
                                .frame(width: geo.size.width - DS.Space.sm * 2, height: maxCardH, alignment: .top)
                                .padding(.horizontal, DS.Space.sm)
                                .padding(.top, topOffset)
                        }
                    }
                    .zIndex(75)
                    .transition(.opacity)
                }

                if showTopCountPicker && !isInsightHovered {
                    GeometryReader { geo in
                        let cardTopOffset: CGFloat = min(max(200, topCountAnchorMaxY + 4), geo.size.height - 46)

                        ZStack(alignment: .topTrailing) {
                            Color.black.opacity(0.001)
                                .frame(width: geo.size.width, height: geo.size.height)
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    withAnimation(.easeOut(duration: 0.12)) {
                                        showTopCountPicker = false
                                    }
                                }

                            topCountFloatingBar
                                .padding(.trailing, DS.Space.sm + 8)
                                .padding(.top, cardTopOffset)
                        }
                    }
                    .zIndex(80)
                    .transition(.opacity)
                }
            }
        }
        .onDisappear {
            insightHoverTask?.cancel()
            insightHoverTask = nil
            copyResetTask?.cancel()
            copyResetTask = nil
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

        return HStack(spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: appState.networkSummary.isWiFi ? "wifi" : "cable.connector.horizontal")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(appState.networkSummary.localIP == "—" ? Color.secondary : DS.Colors.download)

                Text(verbatim: appState.activeLocation?.name ?? appState.networkSummary.networkTitle)
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)

                Text("·")
                    .foregroundStyle(.tertiary)

                Text(verbatim: Fmt.maskIP(appState.networkSummary.localIP, masked: appState.settings.maskPublicIPs))
                    .font(DS.Typography.monoSmall)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(isHeaderActive ? DS.Colors.download.opacity(colorScheme == .dark ? 0.14 : 0.09) : Color.clear)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(isHeaderActive ? DS.Colors.download.opacity(0.70) : Color.clear, lineWidth: 1)
            )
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

            PopoverIconActionButton(
                id: "pop_hdr_dashboard",
                symbol: "macwindow",
                tooltip: "打开主窗口",
                preferredEdge: .bottom,
                size: CGSize(width: 24, height: 24)
            ) {
                onDismissPopover()
                appState.openDashboard(section: .overview)
            }

            PopoverIconActionButton(
                id: "pop_hdr_settings",
                symbol: "gearshape",
                tooltip: "打开设置",
                preferredEdge: .bottom,
                size: CGSize(width: 24, height: 24)
            ) {
                onDismissPopover()
                appState.openDashboard(section: .settings)
            }
        }
        .frame(height: 24)
    }

    private var degradedBanner: some View {
        HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(DS.Colors.statusNotice)
                .font(.system(size: 10.5))
            Text("暂无法按应用统计，当前仅显示总流量")
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer()
        }
        .padding(.horizontal, DS.Space.xs)
        .frame(height: 26)
        .background(DS.Colors.statusNotice.opacity(0.12), in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
    }

    // MARK: - 2. A1 单句结论条（悬停在侧边联动弹出同源带箭头的完整诊断详情，不遮挡主弹窗图表）

    private var insightSentenceStrip: some View {
        let isActive = (hoverCoordinator.activeAnchor == .insightStrip) || isInsightHovered

        return Button {
            insightHoverTask?.cancel()
            isInsightHovered = false
            hoverCoordinator.dismissImmediately()
            onDismissPopover()
            appState.openDashboard(section: .overview)
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                DSStatusDot(level: appState.dailyInsight.level, size: 7)
                    .padding(.top, 2)
                Text(verbatim: appState.dailyInsight.headline)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.primary.opacity(0.9))
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, minHeight: 28, maxHeight: 28, alignment: .topLeading)
            }
            .padding(.horizontal, DS.Space.xs + 2)
            .frame(height: 42)
            .background(
                appState.dailyInsight.level.color.opacity(colorScheme == .dark ? (isActive ? 0.19 : 0.12) : (isActive ? 0.14 : 0.08)),
                in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
                    .strokeBorder(appState.dailyInsight.level.color.opacity(isActive ? 0.65 : 0.24), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .background(anchorGeometryTracker(.insightStrip))
        .onHover { hovering in
            hoverCoordinator.setTriggerHover(anchor: .insightStrip, target: .insight, hovering: hovering)
        }
    }

    // MARK: - 4. 中部统一分段双标签切换器（固定等高 26pt）

    private var middleTabSwitcher: some View {
        DSSegmentedControl(
            selection: Binding(
                get: { appState.settings.popoverSelectedTab },
                set: { newTab in
                    showTopCountPicker = false
                    hoverCoordinator.dismissImmediately()
                    appState.settings.popoverSelectedTab = newTab
                }
            ),
            options: PopoverTabSelection.allCases.map { tab in
                DSSegmentedOption(
                    tab,
                    tab.title,
                    icon: tab == .liveNetwork ? "antenna.radiowaves.left.and.right" : "checkmark.shield"
                )
            },
            height: 26,
            fontSize: 11,
            horizontalPadding: 28
        )
        .frame(maxWidth: .infinity)
    }

    // MARK: - 5A. 页签 ①「网络与实时」（动态适配 Top N 行数且与页签 ② 严格等高零跳动）

    private func liveNetworkTabContent(metrics: LowerTabMetrics) -> some View {
        VStack(spacing: 6) {
            networkInterfacesAndIPCard
                .frame(height: networkCardFixedHeight)

            liveAndTodayProcessesCard(metrics: metrics)
                .frame(height: metrics.tab1ProcessCardHeight)
        }
        .frame(height: metrics.lowerHeight, alignment: .top)
    }

    private var networkInterfacesAndIPCard: some View {
        let hw = appState.diagnostics.hardwareStatus
        let masked = appState.settings.maskPublicIPs
        let pingMs = appState.diagnostics.latestPingMs
        let isPingReady = (pingMs != nil || appState.diagnostics.pingTimedOut)
        let pingLevel: InsightLevel = {
            guard let ms = pingMs else { return appState.diagnostics.pingTimedOut ? .anomaly : .normal }
            if ms < 50 { return .normal }
            if ms <= 150 { return .notice }
            return .anomaly
        }()

        return DSCard(padding: 8) {
            VStack(alignment: .leading, spacing: 3.5) {
                // 多网卡状态（Wi-Fi + 以太网：鼠标悬停高亮并在侧边弹出 iStat 风格详细接口参数面板）
                interfaceHoverableRow(
                    kind: .wifi,
                    symbol: "wifi",
                    title: "Wi‑Fi",
                    summary: hw.wifiSummary,
                    isConnected: hw.wifiConnected
                )

                interfaceHoverableRow(
                    kind: .ethernet,
                    symbol: "cable.connector.horizontal",
                    title: "以太网",
                    summary: hw.ethernetSummary,
                    isConnected: hw.ethernetConnected
                )

                Divider().opacity(0.6)

                // 直连公网 IP（绕过 TUN 物理网卡直连）+ 国旗运营商标签 + 小眼睛打码 + 悬停展开双栈与全网卡面板
                VStack(spacing: 4) {
                    HStack(spacing: 4) {
                        Text("直连公网")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.secondary)
                        Button {
                            appState.settings.maskPublicIPs.toggle()
                        } label: {
                            Image(systemName: masked ? "eye.slash" : "eye")
                                .font(.system(size: 9.5))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .dsTooltip(masked ? "显示完整 IP 地址" : "隐藏部分 IP 段防截图泄露", id: "pop_ip_mask")

                        if let badge = appState.diagnostics.directGeoBadge, !badge.displayText.isEmpty {
                            Text(verbatim: badge.displayText)
                                .font(.system(size: 8.5, weight: .medium))
                                .lineLimit(1)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 0.5)
                                .background(Color.primary.opacity(0.065), in: Capsule())
                        }

                        if !appState.diagnostics.directPublicIPv6.isEmpty {
                            Text("+v6")
                                .font(.system(size: 8, weight: .semibold, design: .monospaced))
                                .foregroundStyle(DS.Colors.upload)
                                .padding(.horizontal, 3.5)
                                .padding(.vertical, 0.5)
                                .background(DS.Colors.upload.opacity(0.13), in: Capsule())
                        }

                        Spacer(minLength: 3)
                        copyableIPButton(rawIP: appState.diagnostics.directPublicIP, tag: "direct", accent: DS.Colors.upload)
                    }
                    .frame(height: 15)

                    // 代理 / TUN 出口 IP + 国家国旗标签
                    HStack(spacing: 4) {
                        Text("代理出口")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.secondary)
                        if let modeTag = appState.diagnostics.detectedProxyModeLabel {
                            Text(verbatim: modeTag)
                                .font(.system(size: 8, weight: .semibold, design: .monospaced))
                                .foregroundStyle(DS.Colors.download)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 0.5)
                                .background(DS.Colors.download.opacity(0.13), in: Capsule())
                        }
                        if let badge = appState.diagnostics.proxyGeoBadge, !badge.displayText.isEmpty {
                            Text(verbatim: badge.displayText)
                                .font(.system(size: 8.5, weight: .medium))
                                .lineLimit(1)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 0.5)
                                .background(Color.primary.opacity(0.065), in: Capsule())
                        }
                        Spacer(minLength: 3)
                        copyableIPButton(rawIP: appState.diagnostics.proxyPublicIP, tag: "proxy", accent: DS.Colors.download)
                    }
                    .frame(height: 15)

                    // 局域网 IP + 本机全网卡双栈计数胶囊（仅点击「共 N 个」胶囊时才弹出明细卡，悬停绝不误触阻挡）
                    HStack(spacing: 4) {
                        Text("本机地址")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.secondary)

                        let totalLocalCount = appState.diagnostics.localAddresses.count
                        let arrowChar = showAllIPsOverlay ? "▾" : "▸"
                        Button {
                            withAnimation(.easeOut(duration: 0.14)) {
                                showAllIPsOverlay.toggle()
                            }
                        } label: {
                            Text(verbatim: totalLocalCount > 1 ? "共 \(totalLocalCount) 个 \(arrowChar)" : "双栈明细 \(arrowChar)")
                                .font(.system(size: 8.5, weight: .semibold))
                                .foregroundStyle(DS.Colors.download)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(DS.Colors.download.opacity(showAllIPsOverlay ? 0.22 : 0.13), in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .dsTooltip("点击展开外网双栈与本机全部网卡地址", id: "pop_all_ips_btn")

                        Spacer(minLength: 3)
                        copyableIPButton(rawIP: appState.networkSummary.localIP, tag: "lan", accent: .primary)
                    }
                    .frame(height: 15)
                }

                Divider().opacity(0.6)

                // 实时 PING 延迟 + 抖动丢包监测行（悬停唤出侧边四段式链路健康 & 原生测速面板）
                let isPingHovered = (hoverCoordinator.activeAnchor == .pingRow)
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
                            Text(verbatim: appState.diagnostics.activePingDisplayTarget)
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

                    Spacer(minLength: 2)

                    if appState.diagnostics.packetLossPercent > 0 {
                        Text(String(format: "丢%.0f%%", appState.diagnostics.packetLossPercent))
                            .font(.system(size: 8.5, weight: .semibold, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(DS.Colors.statusAnomaly)
                            .fixedSize()
                    } else if let j = appState.diagnostics.jitterMs {
                        Text(String(format: "±%.0f", j))
                            .font(.system(size: 8.5, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .fixedSize()
                    }

                    Text(verbatim: pingLatencyText(pingMs: pingMs, timedOut: appState.diagnostics.pingTimedOut))
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .monospacedDigit()
                        .lineLimit(1)
                        .foregroundStyle(isPingReady ? pingLevel.color : Color.secondary)
                        .frame(minWidth: 40, alignment: .trailing)

                    pingSparkBars(history: appState.diagnostics.pingHistoryMs)
                        .frame(width: 44, height: 12)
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

    private func copyableIPButton(rawIP: String, tag: String, accent: Color) -> some View {
        let isCopied = (copiedFieldTag == tag)
        let canCopy = !rawIP.isEmpty && rawIP != "—" && !rawIP.contains("中") && !rawIP.contains("未开启") && !rawIP.contains("失败") && !rawIP.contains("超时")
        let shown = isCopied ? "已复制 ✓" : Fmt.maskIP(rawIP, masked: appState.settings.maskPublicIPs)

        return Button {
            guard canCopy else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(rawIP, forType: .string)
            copiedFieldTag = tag
            copyResetTask?.cancel()
            copyResetTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 1_200_000_000)
                guard !Task.isCancelled else { return }
                copiedFieldTag = nil
            }
        } label: {
            Text(verbatim: shown)
                .font(.system(size: 10, weight: isCopied ? .semibold : .medium, design: .monospaced))
                .monospacedDigit()
                .lineLimit(1)
                .foregroundStyle(isCopied ? DS.Colors.statusNormal : (canCopy ? accent : Color.secondary))
        }
        .buttonStyle(.plain)
        .dsTooltip(canCopy ? "点击复制真实地址" : "", id: "pop_ip_\(tag)")
    }

    private func allIPsFloatingCard(maxHeight: CGFloat) -> some View {
        let diag = appState.diagnostics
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

                Button {
                    withAnimation(.easeOut(duration: 0.12)) {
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
            }

            // 1. 外网双栈出口（绕过 TUN 宽带直连 vs 代理/全局路由）
            VStack(alignment: .leading, spacing: 4) {
                Text("公网双栈出口（点击任一行立即复制）")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.secondary)

                detailIPCopyRow(
                    badgeTitle: "直连宽带 IPv4",
                    badgeTint: DS.Colors.upload,
                    geoText: diag.directGeoBadge?.displayText ?? "",
                    rawIP: diag.directPublicIP,
                    tag: "ov_direct_v4"
                )

                if !diag.directPublicIPv6.isEmpty {
                    detailIPCopyRow(
                        badgeTitle: "直连宽带 IPv6",
                        badgeTint: DS.Colors.upload,
                        geoText: diag.directGeoBadgeV6?.displayText ?? "🇨🇳 IPv6",
                        rawIP: diag.directPublicIPv6,
                        tag: "ov_direct_v6"
                    )
                }

                detailIPCopyRow(
                    badgeTitle: diag.detectedProxyModeLabel != nil ? "代理出口 IPv4 (\(diag.detectedProxyModeLabel!))" : "代理出口 IPv4",
                    badgeTint: DS.Colors.download,
                    geoText: diag.proxyGeoBadge?.displayText ?? "",
                    rawIP: diag.proxyPublicIP,
                    tag: "ov_proxy_v4"
                )

                if !diag.proxyPublicIPv6.isEmpty {
                    detailIPCopyRow(
                        badgeTitle: "代理出口 IPv6",
                        badgeTint: DS.Colors.download,
                        geoText: diag.proxyGeoBadgeV6?.displayText ?? "",
                        rawIP: diag.proxyPublicIPv6,
                        tag: "ov_proxy_v6"
                    )
                }
            }

            Divider().opacity(0.6)

            // 2. 本机全部物理网卡 IPv4 & IPv6 地址
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: "本机物理网卡地址（共 \(diag.localAddresses.count) 个）")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.secondary)

                if diag.localAddresses.isEmpty {
                    Text("未检测到活动物理网卡地址")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                } else {
                    ForEach(diag.localAddresses) { item in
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

        return ViewThatFits(in: .vertical) {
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
            copiedFieldTag = tag
            copyResetTask?.cancel()
            copyResetTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 1_200_000_000)
                guard !Task.isCancelled else { return }
                copiedFieldTag = nil
            }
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

        return HStack(spacing: 5) {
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
        .padding(.horizontal, -3)
        .background(anchorGeometryTracker(anchor))
        .contentShape(Rectangle())
        .onHover { hovering in
            hoverCoordinator.setTriggerHover(anchor: anchor, target: .interface(kind), hovering: hovering)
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

        return DSCard(padding: 8) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 4) {
                    Text("活跃应用")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.secondary)

                    DSSegmentedControl(
                        selection: $appState.settings.popoverProcessSort,
                        options: PopoverProcessSortMode.allCases.map { DSSegmentedOption($0, $0.title) },
                        height: 20,
                        fontSize: 9.5,
                        horizontalPadding: 6
                    )

                    Spacer(minLength: 4)

                    topCountCapsuleButton(topCount: topCount, tooltipId: "pop_live_top_cnt")

                    Button("全部 ›") {
                        onDismissPopover()
                        appState.openDashboard(section: .apps)
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(DS.Colors.download)
                }
                .frame(height: 18)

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
        return VStack(spacing: 4) {
            HStack(spacing: DS.Space.xs) {
                todayBigCard(
                    title: "今日公网 ↑",
                    bytes: t.wanUp,
                    yesterday: appState.yesterdaySamePeriodBucket.wanUp,
                    accent: DS.Colors.upload
                )
                todayBigCard(
                    title: "今日公网 ↓",
                    bytes: t.wanDown,
                    yesterday: appState.yesterdaySamePeriodBucket.wanDown,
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

    private func todayBigCard(title: String, bytes: UInt64, yesterday: UInt64, accent: Color) -> some View {
        let delta = Fmt.deltaPercentText(today: bytes, yesterday: yesterday)
        return DSCard(padding: 8) {
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(verbatim: title)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer()
                    Text(verbatim: delta.text)
                        .font(.system(size: 9, weight: .medium, design: .rounded))
                        .monospacedDigit()
                        .lineLimit(1)
                        .foregroundStyle(
                            delta.isUp == nil ? Color.secondary : (delta.isUp == true ? DS.Colors.upload : DS.Colors.statusNormal)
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
        let upQuotaBytes = (appState.settings.monthlyWanUploadQuotaGB ?? 0) * 1_000_000_000.0
        let ratio: Double = upQuotaBytes > 0
            ? (Double(cyc.wanUp) / upQuotaBytes)
            : (cyc.totalUp > 0 ? Double(cyc.wanUp) / Double(max(1, cyc.totalUp)) : 0)
        let tint: Color = upQuotaBytes > 0
            ? (ratio >= 1.0 ? DS.Colors.statusAnomaly : (ratio >= 0.8 ? DS.Colors.statusNotice : DS.Colors.upload))
            : DS.Colors.upload.opacity(0.65)

        return DSCard(padding: 7) {
            VStack(alignment: .leading, spacing: 3.5) {
                HStack {
                    Text(verbatim: "本周期（\(Fmt.shortDateFormatter.string(from: range.start))起）")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer()
                    Text(verbatim: "公网 ↑\(Fmt.bytes(cyc.wanUp)) · ↓\(Fmt.bytes(cyc.wanDown))")
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .monospacedDigit()
                        .lineLimit(1)
                }
                .frame(height: 13)

                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.primary.opacity(0.08))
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
        let barGradient = isUpload ? DS.Colors.uploadGradient : DS.Colors.downloadGradient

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
            }
            Spacer(minLength: 0)
        }

        return DSCard(padding: 8) {
            VStack(alignment: .leading, spacing: 3.5) {
                HStack(spacing: 5) {
                    Text("今日公网排行")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.secondary)

                    DSSegmentedControl(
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
                    .foregroundStyle(DS.Colors.download)
                }
                .frame(height: 18)

                if apps.isEmpty {
                    Text(isUpload ? "今日暂无公网上传应用记录" : "今日暂无公网下载应用记录")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.tertiary)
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
            withAnimation(.easeOut(duration: 0.12)) {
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
                    withAnimation(.easeOut(duration: 0.12)) {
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

        return HStack(spacing: 4) {
            // 1. DNS 快切下拉胶囊
            Menu {
                ForEach(networkControl.allDNSPresets) { preset in
                    Button {
                        networkControl.applyDNSPreset(preset)
                    } label: {
                        Text(verbatim: "\(preset.name) (\(preset.servers.first ?? "自动"))")
                    }
                }
                Divider()
                Button("并发测速与管理 DNS…") {
                    onDismissPopover()
                    appState.openDashboard(section: .networkControl)
                }
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "globe")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(DS.Colors.download)
                    Text(verbatim: networkControl.activePresetLabel)
                        .font(.system(size: 10.5, weight: .medium))
                        .lineLimit(1)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 7.5, weight: .bold))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
            }
            .menuStyle(.borderlessButton)
            .padding(.horizontal, 6)
            .frame(maxWidth: .infinity)
            .frame(height: 24)
            .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(DS.Colors.cardBorder(colorScheme), lineWidth: 0.8)
            )

            // 2. 系统代理一键开关胶囊
            Button {
                networkControl.setUnifiedSystemProxy(enabled: !proxyOn)
            } label: {
                HStack(spacing: 3) {
                    Circle()
                        .fill(proxyOn ? DS.Colors.statusNormal : Color.secondary.opacity(0.45))
                        .frame(width: 5.5, height: 5.5)
                    Text(verbatim: proxyOn ? "代理:\(networkControl.proxySnapshot.httpPort)" : "代理")
                        .font(.system(size: 10.5, weight: proxyOn ? .semibold : .medium))
                        .foregroundStyle(proxyOn ? DS.Colors.download : .secondary)
                        .lineLimit(1)
                }
                .padding(.horizontal, 6.5)
                .frame(height: 24)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(proxyOn ? DS.Colors.download.opacity(colorScheme == .dark ? 0.16 : 0.11) : DS.Colors.subtleFill(colorScheme))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(proxyOn ? DS.Colors.download.opacity(0.35) : DS.Colors.cardBorder(colorScheme), lineWidth: 0.8)
                )
            }
            .buttonStyle(.plain)
            .fixedSize()
            .dsTooltip(proxyOn ? "点击一键关闭系统代理" : "点击开启系统代理 (127.0.0.1:\(networkControl.preferredProxyPort))", id: "pop_qc_proxy")

            // 3. 一键刷新 DNS 缓存
            Button {
                networkControl.flushDNSCache(deepSystemFlush: false)
                copiedFieldTag = "pop_dns_flushed"
                copyResetTask?.cancel()
                copyResetTask = Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 1_400_000_000)
                    guard !Task.isCancelled else { return }
                    copiedFieldTag = nil
                }
            } label: {
                HStack(spacing: 2.5) {
                    Image(systemName: dnsFlushed ? "checkmark.circle.fill" : "sparkles")
                        .font(.system(size: 9.5, weight: .semibold))
                    Text(dnsFlushed ? "已清" : "清 DNS")
                        .font(.system(size: 10.5, weight: .medium))
                        .lineLimit(1)
                }
                .foregroundStyle(dnsFlushed ? DS.Colors.statusNormal : .secondary)
                .padding(.horizontal, 6)
                .frame(height: 24)
                .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(DS.Colors.cardBorder(colorScheme), lineWidth: 0.8)
                )
            }
            .buttonStyle(.plain)
            .fixedSize()
            .dsTooltip("一键刷新本机 DNS 解析缓存", id: "pop_qc_flush")

            // 4. IP 分流与泄露体检直达
            Button {
                onDismissPopover()
                appState.openDashboard(section: .ipAudit)
            } label: {
                HStack(spacing: 2.5) {
                    Image(systemName: "shield.lefthalf.filled.badge.checkmark")
                        .font(.system(size: 9.5, weight: .semibold))
                    Text("体检")
                        .font(.system(size: 10.5, weight: .medium))
                        .lineLimit(1)
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal, 5.5)
                .frame(height: 24)
                .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(DS.Colors.cardBorder(colorScheme), lineWidth: 0.8)
                )
            }
            .buttonStyle(.plain)
            .fixedSize()
            .dsTooltip("打开 IP 纯净度、分流测试、DNS 与 WebRTC 泄露体检", id: "pop_qc_ipaudit")

            // 5. 断网智能排障医生 / 工具箱直达（断网或 Ping 超时时自动高亮为红色「排障」急救键）
            let hasNetTrouble = appState.diagnostics.pingTimedOut
                || (!appState.diagnostics.hardwareStatus.wifiConnected && !appState.diagnostics.hardwareStatus.ethernetConnected)
            Button {
                onDismissPopover()
                appState.requestedToolboxTab = .doctor
                appState.openDashboard(section: .toolbox)
            } label: {
                HStack(spacing: 2.5) {
                    Image(systemName: hasNetTrouble ? "stethoscope" : "wrench.and.screwdriver")
                        .font(.system(size: 9.5, weight: .semibold))
                    Text(hasNetTrouble ? "排障" : "工具")
                        .font(.system(size: 10.5, weight: hasNetTrouble ? .semibold : .medium))
                        .lineLimit(1)
                }
                .foregroundStyle(hasNetTrouble ? DS.Colors.statusAnomaly : .secondary)
                .padding(.horizontal, 5.5)
                .frame(height: 24)
                .background(
                    (hasNetTrouble ? DS.Colors.statusAnomaly.opacity(0.14) : DS.Colors.subtleFill(colorScheme)),
                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(hasNetTrouble ? DS.Colors.statusAnomaly.opacity(0.42) : DS.Colors.cardBorder(colorScheme), lineWidth: 0.8)
                )
            }
            .buttonStyle(.plain)
            .fixedSize()
            .dsTooltip("打开 7 层断网智能排障医生与全能网络工具箱", id: "pop_qc_toolbox")
        }
        .frame(height: 24)
    }

    // MARK: - 6. 常驻底部 iStat 快捷图标栏（固定高度 24pt）

    private var footerQuickActionBar: some View {
        HStack(spacing: 5) {
            Text(verbatim: "始于 \(Fmt.shortStartTimeFormatter.string(from: appState.sinceDate))")
                .font(.system(size: 9.5, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .lineLimit(1)

            Spacer(minLength: 4)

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

            PopoverIconActionButton(
                id: "pop_ft_refresh",
                symbol: "arrow.clockwise",
                tooltip: "刷新公网出口与硬件状态",
                baseTint: appState.diagnostics.isRefreshingIPs ? DS.Colors.download : .secondary
            ) {
                appState.diagnostics.refreshNetworkAndIPs(force: true)
            }

            Menu {
                Button {
                    _ = NetworkDiagnosticsService.copyDiagnosticSnapshotToClipboard(appState: appState)
                    copiedFieldTag = "ft_snap"
                    copyResetTask?.cancel()
                    copyResetTask = Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 1_400_000_000)
                        guard !Task.isCancelled else { return }
                        copiedFieldTag = nil
                    }
                } label: {
                    Label("复制网络诊断快照", systemImage: "doc.on.clipboard")
                }

                Button {
                    onDismissPopover()
                    appState.connectionsViewMode = .listeningPorts
                    appState.openDashboard(section: .connections)
                } label: {
                    Label("查看本机监听端口", systemImage: "server.rack")
                }

                Divider()

                Button {
                    onDismissPopover()
                    NetworkDiagnosticsService.openSystemNetworkSettings()
                } label: {
                    Label("打开系统网络设置…", systemImage: "network")
                }

                Button {
                    onDismissPopover()
                    NetworkDiagnosticsService.openTerminalApp()
                } label: {
                    Label("打开终端 (Terminal)…", systemImage: "apple.terminal")
                }
            } label: {
                Image(systemName: copiedFieldTag == "ft_snap" ? "checkmark.circle.fill" : "ellipsis.circle")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(copiedFieldTag == "ft_snap" ? DS.Colors.statusNormal : .secondary)
                    .frame(width: 24, height: 22)
                    .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: 5.5, style: .continuous))
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("更多网络快捷工具")
            .dsTooltip(copiedFieldTag == "ft_snap" ? "已复制网络诊断快照" : "更多快捷工具", id: "pop_ft_more")

            Divider()
                .frame(height: 12)
                .opacity(0.45)

            PopoverIconActionButton(
                id: "pop_ft_quit",
                symbol: "power",
                tooltip: "退出 NetMeter",
                isDestructive: true
            ) {
                NSApp.terminate(nil)
            }
        }
        .frame(height: 24)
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
        .padding(.horizontal, DS.Space.xs + 2)
        .frame(height: 26)
        .background(tint.opacity(colorScheme == .dark ? 0.16 : 0.11), in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
                .strokeBorder(tint.opacity(0.34), lineWidth: 0.8)
        )
    }
}

private struct PopoverRealtimePanelView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var live: LiveRateState
    @Binding var hoveredRatePoint: RatePoint?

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
        let pts = live.rateHistory.filter { $0.date >= cutoff }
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
        let peaks = peak60sRates
        let isMirrored = appState.settings.chartStyle == .centeredBars

        DSCard(padding: 10) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Text("实时速率")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.secondary)

                    Spacer()

                    DSSegmentedControl(
                        selection: $appState.settings.chartStyle,
                        options: [
                            DSSegmentedOption(.centeredBars, "频谱", icon: "chart.bar.xaxis"),
                            DSSegmentedOption(.smoothArea, "曲线", icon: "waveform.path.ecg"),
                        ],
                        height: 20,
                        fontSize: 9.5,
                        horizontalPadding: 6
                    )

                    DSSegmentedControl(
                        selection: $appState.settings.rateScope,
                        options: [
                            DSSegmentedOption(.wanOnly, "公网"),
                            DSSegmentedOption(.totalInterface, "全部"),
                        ],
                        height: 20,
                        fontSize: 9.5,
                        horizontalPadding: 7
                    )
                }
                .frame(height: 20)

                HStack(spacing: DS.Space.sm) {
                    rateHeroBlock(
                        label: "上传",
                        arrow: "arrow.up.circle.fill",
                        rate: displayedUpRate,
                        gradient: DS.Colors.uploadGradient,
                        accent: DS.Colors.upload
                    )
                    Divider().frame(height: 30)
                    rateHeroBlock(
                        label: "下载",
                        arrow: "arrow.down.circle.fill",
                        rate: displayedDownRate,
                        gradient: DS.Colors.downloadGradient,
                        accent: DS.Colors.download
                    )
                }

                if isMirrored {
                    DSCenteredMirroredRateChart(
                        points: last60sPoints,
                        windowSeconds: 60,
                        scope: chartScope,
                        slotCount: 72,
                        axisSide: .none,
                        showBottomTimeAxis: false,
                        externalHoveredPoint: hoveredRatePoint
                    )
                    .frame(height: 62)
                } else {
                    smoothArea60sChart
                        .frame(height: 62)
                }

                HStack {
                    Text(verbatim: "峰值上传 \(Fmt.menuRate(peaks.up))")
                        .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                        .monospacedDigit()
                        .lineLimit(1)
                        .foregroundStyle(DS.Colors.upload.opacity(0.9))
                    Spacer(minLength: 4)
                    Text(verbatim: "峰值下载 \(Fmt.menuRate(peaks.down))")
                        .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                        .monospacedDigit()
                        .lineLimit(1)
                        .foregroundStyle(DS.Colors.download.opacity(0.9))
                }
                .frame(height: 13)
            }
        }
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

            if let hp = hoveredRatePoint {
                RuleMark(x: .value("悬停", hp.date))
                    .foregroundStyle(Color.secondary.opacity(0.45))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
            }
        }
        .chartXScale(domain: startDate...endDate)
        .chartYScale(domain: .automatic(includesZero: true))
        .chartXAxis(.hidden)
        .chartYAxis(.hidden)
        .chartLegend(.hidden)
        .chartOverlay { proxy in
            GeometryReader { geo in
                ZStack(alignment: .topLeading) {
                    Rectangle()
                        .fill(Color.clear)
                        .contentShape(Rectangle())
                        .onContinuousHover { phase in
                            switch phase {
                            case .active(let loc):
                                if let plotFrame = proxy.plotFrame {
                                    let plotRect = geo[plotFrame]
                                    let x = loc.x - plotRect.origin.x
                                    if x >= -4 && x <= plotRect.width + 4,
                                       let date: Date = proxy.value(atX: min(max(0, x), plotRect.width)) {
                                        hoveredRatePoint = last60sPoints.min(by: {
                                            abs($0.date.timeIntervalSince(date)) < abs($1.date.timeIntervalSince(date))
                                        })
                                    } else {
                                        hoveredRatePoint = nil
                                    }
                                }
                            case .ended:
                                hoveredRatePoint = nil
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
                                uploadText: Fmt.menuRate(hUp),
                                downloadText: Fmt.menuRate(hDown),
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
    var size: CGSize = CGSize(width: 24, height: 22)
    var baseTint: Color = .secondary
    var isDestructive: Bool = false
    let action: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var isHovered: Bool = false

    var body: some View {
        let fg: Color = {
            if isHovered {
                return isDestructive ? DS.Colors.statusAnomaly : .primary
            }
            return baseTint
        }()

        let bg: Color = {
            if isHovered {
                return isDestructive
                    ? DS.Colors.statusAnomaly.opacity(colorScheme == .dark ? 0.20 : 0.13)
                    : Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.09)
            }
            return DS.Colors.subtleFill(colorScheme)
        }()

        let border: Color = {
            if isHovered {
                return isDestructive
                    ? DS.Colors.statusAnomaly.opacity(0.38)
                    : DS.Colors.cardBorder(colorScheme)
            }
            return .clear
        }()

        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(fg)
                .frame(width: size.width, height: size.height)
                .background(bg, in: RoundedRectangle(cornerRadius: 5.5, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 5.5, style: .continuous)
                        .strokeBorder(border, lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
        .accessibilityLabel(tooltip)
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.10)) {
                isHovered = hovering
            }
        }
        .dsTooltip(tooltip, id: id, preferredEdge: preferredEdge)
    }
}
