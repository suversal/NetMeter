import AppKit
import Charts
import SwiftUI

/// B5 Popover 精修：一行轻量头部 + A1 单句结论条 + 60s 实时图 + 公网↑/↓两张大卡片 + 局域网/未归类一行小字 + Top 5 真实应用跳转详情
struct PopoverView: View {
    @ObservedObject var appState: AppState
    var onDismissPopover: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var chartScope: RateScopeMode = .wanOnly
    @State private var showUnclassifiedPopover = false
    @State private var hoveredRatePoint: RatePoint?
    @State private var isInsightHovered: Bool
    @State private var insightHoverTask: Task<Void, Never>? = nil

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

    var body: some View {
        VStack(spacing: DS.Space.xs) {
            lightHeaderRow

            if !appState.nettopAvailable {
                degradedBanner
            }

            insightSentenceStrip
            realtimePanel
            todayHeroAndLanSection
            billingCycleCompactRow
            topAppsSection
            footerBar
        }
        .padding(DS.Space.sm)
        .frame(width: 360)
        .fixedSize(horizontal: false, vertical: true)
        .background(.ultraThinMaterial)
        .overlay(alignment: .topLeading) {
            if isInsightHovered {
                GeometryReader { geo in
                    let topOffset: CGFloat = appState.nettopAvailable
                        ? (DS.Space.sm + 24 + DS.Space.xs + 42 + 4)
                        : (DS.Space.sm + 24 + DS.Space.xs + 26 + DS.Space.xs + 42 + 4)
                    let maxAvailableH = max(120, geo.size.height - topOffset - DS.Space.sm)

                    DSInsightPreviewOverlayCard(
                        insight: appState.dailyInsight,
                        footerHint: "点击卡片可打开主窗口概览",
                        maxHeight: maxAvailableH
                    )
                    .frame(width: geo.size.width - DS.Space.sm * 2, height: maxAvailableH, alignment: .top)
                    .padding(.horizontal, DS.Space.sm)
                    .padding(.top, topOffset)
                }
                .zIndex(50)
                .allowsHitTesting(false)
                .transition(.opacity)
            }
        }
        .onDisappear {
            insightHoverTask?.cancel()
            insightHoverTask = nil
        }
    }

    // MARK: - 1. 轻量单行头部（网络图标 + 名称 + IP 一行显示）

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

            Text(verbatim: appState.networkSummary.localIP)
                .font(DS.Typography.monoSmall)
                .foregroundStyle(.secondary)
                .lineLimit(1)

            Spacer(minLength: 4)

            Button {
                onDismissPopover()
                appState.openDashboard(section: .overview)
            } label: {
                Image(systemName: "macwindow")
                    .font(.system(size: 12, weight: .medium))
                    .frame(width: 24, height: 24)
                    .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            .buttonStyle(.plain)
            .help("打开主窗口")

            Button {
                onDismissPopover()
                appState.openDashboard(section: .settings)
            } label: {
                Image(systemName: "gearshape")
                    .font(.system(size: 12, weight: .medium))
                    .frame(width: 24, height: 24)
                    .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            .buttonStyle(.plain)
            .help("打开设置")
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

    // MARK: - 2. A1 单句结论条（带三级状态圆点，悬停即时弹出完整浮动详情卡，点击跳主窗口概览）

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

    // MARK: - 3. 实时面板（SF Pro Rounded 数字单位分离 + 60s 面积图）

    private var realtimePanel: some View {
        DSCard(padding: DS.Space.xs + 2) {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("实时速率")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    HStack(spacing: 2) {
                        scopePill(title: "公网", mode: .wanOnly)
                        scopePill(title: "全部", mode: .totalInterface)
                    }
                    .padding(2)
                    .background(Color.primary.opacity(0.07), in: Capsule())
                }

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

                let endDate = last60sPoints.last?.date ?? Date()
                let startDate = endDate.addingTimeInterval(-60)

                Chart {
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
                .chartYAxis {
                    AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) { value in
                        AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5, dash: [3, 3]))
                            .foregroundStyle(DS.Colors.chartGrid)
                        AxisValueLabel {
                            if let v = value.as(Double.self) {
                                Text(verbatim: Fmt.menuRate(max(0, v)))
                                    .font(.system(size: 8.5, design: .monospaced))
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                                    .frame(width: 52, alignment: .trailing)
                            }
                        }
                    }
                }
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
                .frame(height: 56)
            }
        }
    }

    private func scopePill(title: String, mode: RateScopeMode) -> some View {
        let selected = chartScope == mode
        return Button {
            withAnimation(.easeOut(duration: 0.2)) {
                chartScope = mode
            }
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
        VStack(alignment: .leading, spacing: 2) {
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
                Text(verbatim: Fmt.mbps(rate))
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

    // MARK: - 4. B5「公网↑ / 公网↓」两张大卡片 +「局域网 / 未归类」一行小字

    private var todayHeroAndLanSection: some View {
        let t = appState.todayBucket
        return VStack(spacing: 5) {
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
            .frame(height: 20)
        }
    }

    private func todayBigCard(title: String, bytes: UInt64, yesterday: UInt64, accent: Color) -> some View {
        let delta = Fmt.deltaPercentText(today: bytes, yesterday: yesterday)
        return DSCard(padding: DS.Space.xs + 2) {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(verbatim: title)
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer()
                    Text(verbatim: delta.text)
                        .font(.system(size: 9.5, weight: .medium, design: .rounded))
                        .monospacedDigit()
                        .lineLimit(1)
                        .foregroundStyle(
                            delta.isUp == nil ? Color.secondary : (delta.isUp == true ? DS.Colors.upload : DS.Colors.statusNormal)
                        )
                }
                .frame(height: 14)
                DSMetricBytesText(bytes: bytes, size: 19, color: accent)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: - 5. 本计费周期紧凑条

    private var billingCycleCompactRow: some View {
        let range = TimeBucket.billingCycleRange(startDay: appState.settings.billingStartDay)
        let cyc = appState.billingCycleBucket
        let upQuotaBytes = (appState.settings.monthlyWanUploadQuotaGB ?? 0) * 1_000_000_000.0

        return DSCard(padding: DS.Space.xs + 1) {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(verbatim: "本周期（\(Fmt.shortDateFormatter.string(from: range.start))起）")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(verbatim: "公网 ↑\(Fmt.bytes(cyc.wanUp)) · ↓\(Fmt.bytes(cyc.wanDown))")
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .monospacedDigit()
                }
                if upQuotaBytes > 0 {
                    let ratio = Double(cyc.wanUp) / upQuotaBytes
                    let tint = ratio >= 1.0 ? DS.Colors.statusAnomaly : (ratio >= 0.8 ? DS.Colors.statusNotice : DS.Colors.upload)
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.primary.opacity(0.08))
                            Capsule()
                                .fill(tint)
                                .frame(width: max(6, geo.size.width * min(1.0, ratio)))
                        }
                    }
                    .frame(height: 4.5)
                }
            }
        }
    }

    // MARK: - 6. Top 5 真实上传应用（带经代理徽标，点击直接跳到应用详情）

    private var topAppsSection: some View {
        let apps = appState.top5WanUploadApps
        let maxUp = max(1, apps.first?.wanUp ?? 1)
        let totalWanUp = max(1, appState.todayBucket.wanUp)

        return DSCard(padding: DS.Space.xs + 2) {
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text("今日公网上传 Top 5")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("全部明细 ›") {
                        onDismissPopover()
                        appState.openDashboard(section: .apps)
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(DS.Colors.download)
                }

                if apps.isEmpty {
                    Text("今日暂无公网上传应用记录")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.tertiary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                } else {
                    VStack(spacing: 5) {
                        ForEach(apps) { app in
                            Button {
                                onDismissPopover()
                                appState.openDashboard(section: .apps, focusProcess: app.process)
                            } label: {
                                HStack(spacing: 7) {
                                    Image(nsImage: AppResolver.shared.icon(rawName: app.process, bundleId: app.bundleId, path: app.path))
                                        .resizable()
                                        .frame(width: 20, height: 20)

                                    VStack(alignment: .leading, spacing: 2.5) {
                                        HStack(spacing: 4) {
                                            Text(verbatim: app.displayName)
                                                .font(.system(size: 11.5, weight: .medium))
                                                .lineLimit(1)
                                            if app.isProxiedEstimate {
                                                Text("经代理")
                                                    .font(.system(size: 8.5, weight: .semibold))
                                                    .foregroundStyle(DS.Colors.download)
                                                    .padding(.horizontal, 4.5)
                                                    .padding(.vertical, 0.5)
                                                    .background(DS.Colors.download.opacity(0.14), in: Capsule())
                                                    .fixedSize()
                                            }
                                            Spacer(minLength: 4)
                                            Text(verbatim: (app.isProxiedEstimate ? "≈ " : "") + Fmt.bytes(app.wanUp))
                                                .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                                                .monospacedDigit()
                                                .lineLimit(1)
                                                .foregroundStyle(DS.Colors.upload)
                                                .frame(minWidth: 58, alignment: .trailing)
                                            let rawPct = Double(app.wanUp) / Double(totalWanUp) * 100.0
                                            Text(verbatim: (rawPct > 0 && rawPct < 1.0) ? "<1%" : String(format: "%2.0f%%", min(100, rawPct)))
                                                .font(.system(size: 9, design: .monospaced))
                                                .monospacedDigit()
                                                .lineLimit(1)
                                                .foregroundStyle(.secondary)
                                                .frame(width: 28, alignment: .trailing)
                                        }

                                        GeometryReader { geo in
                                            ZStack(alignment: .leading) {
                                                Capsule().fill(Color.primary.opacity(0.07))
                                                Capsule()
                                                    .fill(DS.Colors.uploadGradient)
                                                    .frame(width: max(4, geo.size.width * (Double(app.wanUp) / Double(maxUp))))
                                            }
                                        }
                                        .frame(height: 3)
                                    }
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
    }

    // MARK: - 7. 底部栏

    private var footerBar: some View {
        HStack {
            Text(verbatim: "统计开始于 \(Fmt.fullDateTimeFormatter.string(from: appState.sinceDate))")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer()
            Button {
                NSApp.terminate(nil)
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "power")
                        .font(.system(size: 9.5, weight: .semibold))
                    Text("退出")
                        .font(.system(size: 10.5, weight: .medium))
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            .buttonStyle(.plain)
        }
    }
}
