import AppKit
import Charts
import SwiftUI

/// v3.5 Popover 精修（融合 iStat Menus 网络监控与 NetMeter 运营商上行对账）：
/// 常驻上半区（单行头部 + 悬停即刻弹出完整详情的 A1 摘要条 + 60s 居中镜像频谱/平滑面积图 + 峰值速率行）
/// + 零位移固定高度双页签下半区（① 网络与实时：多网卡状态 / 直连与代理双出口 IP 复制与打码 / 实时 PING / 实时与今日进程排行；② 流量对账：今日公网↑↓ / 局域网未归类 / 计费周期 / Top 5 应用）
/// + 常驻底部 iStat 快捷图标栏
struct PopoverView: View {
    @ObservedObject var appState: AppState
    var onDismissPopover: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var chartScope: RateScopeMode = .wanOnly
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
    @State private var reconcileTopDirection: ReconcileTopDirection = .upload

    private let lowerTabFixedHeight: CGFloat = 288

    init(
        appState: AppState,
        onDismissPopover: @escaping () -> Void,
        initialHoveredPoint: RatePoint? = nil,
        initialInsightHovered: Bool = false
    ) {
        self.appState = appState
        self.onDismissPopover = onDismissPopover
        _hoveredRatePoint = State(initialValue: initialHoveredPoint)
        _isInsightHovered = State(initialValue: initialInsightHovered)
    }

    private var displayedUpRate: Double {
        chartScope == .wanOnly ? appState.wanUpRate : appState.totalUpRate
    }

    private var displayedDownRate: Double {
        chartScope == .wanOnly ? appState.wanDownRate : appState.totalDownRate
    }

    private var last60sPoints: [RatePoint] {
        let cutoff = Date().addingTimeInterval(-62)
        let pts = appState.rateHistory.filter { $0.date >= cutoff }
        return pts.isEmpty ? Array(appState.rateHistory.suffix(30)) : pts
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
        DSInstantTooltipHost(coordinateSpaceName: "popoverTooltipSpace") {
            VStack(spacing: 7) {
                lightHeaderRow

                if !appState.nettopAvailable {
                    degradedBanner
                }

                insightSentenceStrip
                realtimePanel
                middleTabSwitcher

                ZStack(alignment: .top) {
                    if appState.settings.popoverSelectedTab == .liveNetwork {
                        liveNetworkTabContent
                    } else {
                        reconcileTabContent
                    }
                }
                .frame(height: lowerTabFixedHeight, alignment: .top)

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
                        let topOffset: CGFloat = appState.nettopAvailable ? 136 : 169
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
            }
        }
        .onDisappear {
            insightHoverTask?.cancel()
            insightHoverTask = nil
            copyResetTask?.cancel()
            copyResetTask = nil
            showAllIPsOverlay = false
        }
    }

    // MARK: - 1. 轻量单行头部

    private var lightHeaderRow: some View {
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
            Text("无法获取应用级数据，当前仅显示物理网卡总量")
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer()
        }
        .padding(.horizontal, DS.Space.xs)
        .frame(height: 26)
        .background(DS.Colors.statusNotice.opacity(0.12), in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
    }

    // MARK: - 2. A1 单句结论条（完整保留悬停即刻弹出 DSInsightPreviewOverlayCard 浮动预览）

    private var insightSentenceStrip: some View {
        Button {
            insightHoverTask?.cancel()
            isInsightHovered = false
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
                appState.dailyInsight.level.color.opacity(colorScheme == .dark ? (isInsightHovered ? 0.18 : 0.12) : (isInsightHovered ? 0.13 : 0.08)),
                in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
                    .strokeBorder(appState.dailyInsight.level.color.opacity(isInsightHovered ? 0.50 : 0.24), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            insightHoverTask?.cancel()
            insightHoverTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: hovering ? 75_000_000 : 120_000_000)
                guard !Task.isCancelled else { return }
                withAnimation(.easeOut(duration: 0.16)) {
                    isInsightHovered = hovering
                }
            }
        }
    }

    // MARK: - 3. 实时面板（大字速率 + 60s 居中镜像频谱/面积曲线 + 窗口峰值速率行）

    private var realtimePanel: some View {
        let peaks = peak60sRates
        let isMirrored = appState.settings.chartStyle == .centeredBars

        return DSCard(padding: 10) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Text("实时速率")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.secondary)

                    Spacer()

                    Button {
                        appState.settings.chartStyle = isMirrored ? .smoothArea : .centeredBars
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: isMirrored ? "chart.bar.xaxis" : "waveform.path.ecg")
                                .font(.system(size: 9.5, weight: .semibold))
                            Text(isMirrored ? "频谱" : "面积")
                                .font(.system(size: 9.5, weight: .medium))
                        }
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2.5)
                        .background(Color.primary.opacity(0.07), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .dsTooltip("切换居中镜像频谱图 / 平滑面积图", id: "pop_chart_style")

                    HStack(spacing: 2) {
                        scopePill(title: "公网", mode: .wanOnly)
                        scopePill(title: "全部", mode: .totalInterface)
                    }
                    .padding(2)
                    .background(Color.primary.opacity(0.07), in: Capsule())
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

                // 60s 窗口峰值速率单行展示
                HStack {
                    Text(verbatim: "峰值上传: \(Fmt.menuRate(peaks.up))")
                        .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                        .monospacedDigit()
                        .lineLimit(1)
                        .foregroundStyle(DS.Colors.upload.opacity(0.9))
                    Spacer(minLength: 4)
                    Text(verbatim: "峰值下载: \(Fmt.menuRate(peaks.down))")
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

    private func scopePill(title: String, mode: RateScopeMode) -> some View {
        let selected = chartScope == mode
        return Button {
            chartScope = mode
        } label: {
            Text(verbatim: title)
                .font(.system(size: 10, weight: selected ? .semibold : .regular))
                .foregroundStyle(selected ? Color.primary : Color.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 2)
                .background(selected ? DS.Colors.cardSurface(colorScheme) : Color.clear, in: Capsule())
        }
        .buttonStyle(.plain)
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

    // MARK: - 4. 中部胶囊双标签切换器（固定等高 26pt）

    private var middleTabSwitcher: some View {
        HStack(spacing: 4) {
            ForEach(PopoverTabSelection.allCases) { tab in
                let selected = appState.settings.popoverSelectedTab == tab
                Button {
                    appState.settings.popoverSelectedTab = tab
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: tab == .liveNetwork ? "antenna.radiowaves.left.and.right" : "checkmark.shield")
                            .font(.system(size: 10, weight: .semibold))
                        Text(verbatim: tab.title)
                            .font(.system(size: 11, weight: selected ? .semibold : .medium))
                    }
                    .foregroundStyle(selected ? Color.primary : Color.secondary)
                    .frame(maxWidth: .infinity)
                    .frame(height: 22)
                    .background(
                        selected ? DS.Colors.cardSurface(colorScheme) : Color.clear,
                        in: Capsule()
                    )
                    .overlay(
                        Capsule()
                            .strokeBorder(selected ? DS.Colors.cardBorder(colorScheme) : Color.clear, lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
            }
        }
        .padding(2)
        .frame(height: 26)
        .background(Color.primary.opacity(0.065), in: Capsule())
    }

    // MARK: - 5A. 页签 ①「网络与实时」（精确总高 144 + 6 + 138 = 288pt）

    private var liveNetworkTabContent: some View {
        VStack(spacing: 6) {
            networkInterfacesAndIPCard
                .frame(height: 144)

            liveAndTodayProcessesCard
                .frame(height: 138)
        }
        .frame(height: lowerTabFixedHeight, alignment: .top)
    }

    private var networkInterfacesAndIPCard: some View {
        let hw = appState.diagnostics.hardwareStatus
        let masked = appState.settings.maskPublicIPs
        let pingMs = appState.diagnostics.latestPingMs
        let pingLevel: InsightLevel = {
            guard let ms = pingMs else { return appState.diagnostics.pingTimedOut ? .anomaly : .normal }
            if ms < 50 { return .normal }
            if ms <= 150 { return .notice }
            return .anomaly
        }()

        return DSCard(padding: 8) {
            VStack(alignment: .leading, spacing: 4) {
                // 多网卡状态（Wi-Fi + 以太网）
                HStack(spacing: 5) {
                    Image(systemName: "wifi")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(hw.wifiConnected ? DS.Colors.statusNormal : Color.secondary)
                        .frame(width: 13)
                    Text("Wi‑Fi")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    Text(verbatim: hw.wifiSummary)
                        .font(.system(size: 10, design: .monospaced))
                        .monospacedDigit()
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .foregroundStyle(hw.wifiConnected ? .primary : .tertiary)
                }
                .frame(height: 14)

                HStack(spacing: 5) {
                    Image(systemName: "cable.connector.horizontal")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(hw.ethernetConnected ? DS.Colors.statusNormal : Color.secondary)
                        .frame(width: 13)
                    Text("以太网")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    Text(verbatim: hw.ethernetSummary)
                        .font(.system(size: 10, design: .monospaced))
                        .monospacedDigit()
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .foregroundStyle(hw.ethernetConnected ? .primary : .tertiary)
                }
                .frame(height: 14)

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

                // 实时 PING 延迟监测行（点击目标胶囊快速切换预设：网关 -> 223.5.5.5 -> 自定义）
                HStack(spacing: 5) {
                    DSStatusDot(level: pingLevel, size: 6.5)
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
                    .dsTooltip("点击切换 PING 目标（默认网关 / 223.5.5.5 / 自定义）", id: "pop_ping_target")

                    Spacer(minLength: 2)

                    Text(verbatim: pingLatencyText(pingMs: pingMs, timedOut: appState.diagnostics.pingTimedOut))
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .monospacedDigit()
                        .lineLimit(1)
                        .foregroundStyle(pingLevel.color)
                        .frame(width: 48, alignment: .trailing)

                    pingSparkBars(history: appState.diagnostics.pingHistoryMs)
                        .frame(width: 46, height: 12)
                }
                .frame(height: 16)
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

    // MARK: - 进程排行卡片（支持「实时网速」与「今日公网」一键切换，恒定 5 行不塌陷）

    private var liveAndTodayProcessesCard: some View {
        let sortMode = appState.settings.popoverProcessSort

        return DSCard(padding: 8) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 4) {
                    Text("进程流量")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.secondary)

                    HStack(spacing: 2) {
                        ForEach(PopoverProcessSortMode.allCases) { m in
                            let sel = sortMode == m
                            Button {
                                appState.settings.popoverProcessSort = m
                            } label: {
                                Text(verbatim: m.title)
                                    .font(.system(size: 9.5, weight: sel ? .semibold : .regular))
                                    .foregroundStyle(sel ? Color.primary : Color.secondary)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1.5)
                                    .background(sel ? DS.Colors.cardSurface(colorScheme) : Color.clear, in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(1.5)
                    .background(Color.primary.opacity(0.07), in: Capsule())

                    Spacer(minLength: 4)

                    Button("全部 ›") {
                        onDismissPopover()
                        appState.openDashboard(section: .apps)
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(DS.Colors.download)
                }
                .frame(height: 18)

                VStack(spacing: 2.5) {
                    ForEach(0..<5, id: \.self) { slot in
                        if sortMode == .liveRate {
                            if slot < appState.liveTop5Processes.count {
                                let item = appState.liveTop5Processes[slot]
                                compactDualMetricProcessRow(
                                    rawProcess: item.process,
                                    displayName: item.displayName,
                                    bundleId: item.bundleId,
                                    path: item.path,
                                    isProxied: item.isProxied,
                                    upText: "↑\(Fmt.menuRate(item.upRate))",
                                    downText: "↓\(Fmt.menuRate(item.downRate))"
                                )
                            } else {
                                emptyProcessPlaceholderRow(slot: slot, emptyHint: slot == 0 ? "当前无瞬时活跃传输进程" : nil)
                            }
                        } else {
                            if slot < appState.top5WanUploadApps.count {
                                let app = appState.top5WanUploadApps[slot]
                                compactDualMetricProcessRow(
                                    rawProcess: app.process,
                                    displayName: app.displayName,
                                    bundleId: app.bundleId,
                                    path: app.path,
                                    isProxied: app.isProxiedEstimate,
                                    upText: "↑\(Fmt.bytes(app.wanUp))",
                                    downText: "↓\(Fmt.bytes(app.wanDown))"
                                )
                            } else {
                                emptyProcessPlaceholderRow(slot: slot, emptyHint: slot == 0 ? "今日暂无公网传输应用记录" : nil)
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    private func compactDualMetricProcessRow(
        rawProcess: String,
        displayName: String,
        bundleId: String,
        path: String,
        isProxied: Bool,
        upText: String,
        downText: String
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
                    .font(.system(size: 10.5, weight: .medium))
                    .lineLimit(1)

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
                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .foregroundStyle(DS.Colors.upload)
                    .frame(width: 62, alignment: .trailing)

                Text(verbatim: downText)
                    .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .foregroundStyle(DS.Colors.download)
                    .frame(width: 62, alignment: .trailing)
            }
            .frame(height: 18)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func emptyProcessPlaceholderRow(slot: Int, emptyHint: String?) -> some View {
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

    // MARK: - 5B. 页签 ②「流量对账」（精确总高 76 + 6 + 36 + 6 + 164 = 288pt）

    private var reconcileTabContent: some View {
        VStack(spacing: 6) {
            todayHeroAndLanSection
                .frame(height: 76)

            billingCycleCompactRow
                .frame(height: 36)

            topAppsSection
                .frame(height: 164)
        }
        .frame(height: lowerTabFixedHeight, alignment: .top)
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
                        Text("局域网与未归类说明")
                            .font(.system(size: 12, weight: .semibold))
                        Text("局域网传输（如 SMB 共享）不经过外网；「未归类」含 App 未运行期间补算的物理网卡计数、内网高速下载回传的纯 TCP ACK 确认帧及协议帧头开销。")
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

    private var topAppsSection: some View {
        let isUpload = (reconcileTopDirection == .upload)
        let apps = isUpload ? appState.top5WanUploadApps : appState.top5WanDownloadApps
        let maxVal = max(1, isUpload ? (apps.first?.wanUp ?? 1) : (apps.first?.wanDown ?? 1))
        let totalWan = max(1, isUpload ? appState.todayBucket.wanUp : appState.todayBucket.wanDown)
        let accentColor = isUpload ? DS.Colors.upload : DS.Colors.download
        let barGradient = isUpload ? DS.Colors.uploadGradient : DS.Colors.downloadGradient

        return DSCard(padding: 8) {
            VStack(alignment: .leading, spacing: 3.5) {
                HStack(spacing: 5) {
                    Text("今日公网 Top 5")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.secondary)

                    HStack(spacing: 2) {
                        ForEach(ReconcileTopDirection.allCases) { dir in
                            let sel = (reconcileTopDirection == dir)
                            let dirTint = (dir == .upload) ? DS.Colors.upload : DS.Colors.download
                            Button {
                                reconcileTopDirection = dir
                            } label: {
                                Text(verbatim: dir.rawValue)
                                    .font(.system(size: 9.5, weight: sel ? .semibold : .regular))
                                    .foregroundStyle(sel ? dirTint : Color.secondary)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1.5)
                                    .background(sel ? DS.Colors.cardSurface(colorScheme) : Color.clear, in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(1.5)
                    .background(Color.primary.opacity(0.07), in: Capsule())

                    Spacer(minLength: 4)

                    Button("全部明细 ›") {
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
                } else {
                    VStack(spacing: 3.5) {
                        ForEach(apps.prefix(5)) { app in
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
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    // MARK: - 6. 常驻底部 iStat 快捷图标栏（固定高度 24pt）

    private var footerQuickActionBar: some View {
        HStack(spacing: 4) {
            Text(verbatim: "始于 \(Fmt.shortStartTimeFormatter.string(from: appState.sinceDate))")
                .font(.system(size: 9.5, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .lineLimit(1)

            Spacer(minLength: 4)

            PopoverIconActionButton(
                id: "pop_ft_dashboard",
                symbol: "macwindow",
                tooltip: "打开主窗口概览"
            ) {
                onDismissPopover()
                appState.openDashboard(section: .overview)
            }

            PopoverIconActionButton(
                id: "pop_ft_netpref",
                symbol: "network",
                tooltip: "打开系统网络设置"
            ) {
                onDismissPopover()
                NetworkDiagnosticsService.openSystemNetworkSettings()
            }

            PopoverIconActionButton(
                id: "pop_ft_terminal",
                symbol: "apple.terminal",
                tooltip: "启动终端 (Terminal)"
            ) {
                onDismissPopover()
                NetworkDiagnosticsService.openTerminalApp()
            }

            PopoverIconActionButton(
                id: "pop_ft_refresh",
                symbol: "arrow.clockwise",
                tooltip: "刷新公网 IP 与网卡状态",
                baseTint: appState.diagnostics.isRefreshingIPs ? DS.Colors.download : .secondary
            ) {
                appState.diagnostics.refreshNetworkAndIPs(force: true)
            }

            PopoverIconActionButton(
                id: "pop_ft_report",
                symbol: "doc.richtext",
                tooltip: "生成 PDF 流量对账报告"
            ) {
                onDismissPopover()
                appState.openDashboard(section: .report)
            }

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
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.10)) {
                isHovered = hovering
            }
        }
        .dsTooltip(tooltip, id: id, preferredEdge: preferredEdge)
    }
}
