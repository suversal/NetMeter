import Charts
import SwiftUI

/// B2 & A6 & A8 历史趋势与账单页（对称多口径重构：公网 ↑↓、空闲 ↑↓、局域网 ↑↓、接口总计 ↑↓ 全维度支持柱状图、7×24 热力图与明细排序表格）
struct HistoryPageView: View {
    @ObservedObject var appState: AppState
    @Environment(\.colorScheme) private var colorScheme

    enum Granularity: String, CaseIterable, Identifiable {
        case daily = "按日"
        case monthly = "按月"
        var id: String { rawValue }
    }

    enum HistoryChartMetric: String, CaseIterable, Identifiable {
        case wan = "公网流量"
        case idle = "空闲时段"
        case lan = "局域网"
        case total = "接口总计"
        var id: String { rawValue }
    }

    enum HeatmapMetric: String, CaseIterable, Identifiable {
        case wanUp = "公网↑"
        case wanDown = "公网↓"
        case idleUp = "空闲↑"
        case idleDown = "空闲↓"
        case lan = "局域网"
        case total = "总流量"

        var id: String { rawValue }

        var tint: Color {
            switch self {
            case .wanUp: return DS.Colors.upload
            case .wanDown: return DS.Colors.download
            case .idleUp, .idleDown: return DS.Colors.statusNotice
            case .lan: return DS.Colors.lan
            case .total: return DS.Colors.download
            }
        }

        func value(in b: TrafficBucket) -> UInt64 {
            switch self {
            case .wanUp: return b.wanUp
            case .wanDown: return b.wanDown
            case .idleUp: return b.idleWanUp
            case .idleDown: return b.idleWanDown
            case .lan: return b.lanUp &+ b.lanDown
            case .total: return max(b.totalUp &+ b.totalDown, b.wanUp &+ b.wanDown &+ b.lanUp &+ b.lanDown)
            }
        }

        var prefixSymbol: String {
            switch self {
            case .wanUp, .idleUp: return "↑"
            case .wanDown, .idleDown: return "↓"
            case .lan, .total: return ""
            }
        }
    }

    private static let weekdayLabels = ["周一", "周二", "周三", "周四", "周五", "周六", "周日"]

    @State private var granularity: Granularity = .daily
    @State private var chartMetric: HistoryChartMetric = .wan
    @State private var heatmapMetric: HeatmapMetric = .wanUp
    @State private var pageOffset: Int = 0
    @State private var rows: [PeriodTrafficRow]
    @State private var previousPeriodBucket: TrafficBucket? = nil
    @State private var heatmapCells: [HeatmapCell]
    @State private var currentHeatmapAnchor: Date = Date()
    @State private var reloadSeq: UInt64 = 0
    @State private var isLoadingHistory: Bool = false
    @State private var hoveredRow: PeriodTrafficRow?
    @State private var hoveredHeatCell: HeatmapCell?
    @State private var heatmapGridWidth: CGFloat = 600
    @State private var drilldownSnapshot: Database.TimeMachineDrilldownSnapshot? = nil
    @State private var isLoadingDrilldown: Bool = false

    enum HistorySortField {
        case period
        case wanUp
        case wanDown
        case idleWanUp
        case idleWanDown
        case lanUp
        case lanDown
        case totalUp
        case totalDown
    }

    @State private var sortField: HistorySortField = .period
    @State private var sortAscending: Bool = false
    private let hasInjectedInitialData: Bool

    init(
        appState: AppState,
        initialRows: [PeriodTrafficRow] = [],
        initialHeatmapCells: [HeatmapCell] = [],
        initialHoveredRow: PeriodTrafficRow? = nil,
        initialHoveredHeatCell: HeatmapCell? = nil
    ) {
        self.appState = appState
        self.hasInjectedInitialData = !initialRows.isEmpty || !initialHeatmapCells.isEmpty
        _rows = State(initialValue: initialRows)
        _heatmapCells = State(initialValue: initialHeatmapCells)
        _hoveredRow = State(initialValue: initialHoveredRow)
        _hoveredHeatCell = State(initialValue: initialHoveredHeatCell)
    }

    private func hasAnyTraffic(_ b: TrafficBucket) -> Bool {
        b.totalUp > 0 || b.totalDown > 0 || b.wanUp > 0 || b.wanDown > 0 || b.lanUp > 0 || b.lanDown > 0
    }

    private static func mergeLiveBucketIfGreater(dbBucket: TrafficBucket, liveBucket: TrafficBucket) -> TrafficBucket {
        TrafficBucket(
            wanUp: max(dbBucket.wanUp, liveBucket.wanUp),
            wanDown: max(dbBucket.wanDown, liveBucket.wanDown),
            lanUp: max(dbBucket.lanUp, liveBucket.lanUp),
            lanDown: max(dbBucket.lanDown, liveBucket.lanDown),
            totalUp: max(dbBucket.totalUp, liveBucket.totalUp),
            totalDown: max(dbBucket.totalDown, liveBucket.totalDown),
            idleWanUp: max(dbBucket.idleWanUp, liveBucket.idleWanUp),
            idleWanDown: max(dbBucket.idleWanDown, liveBucket.idleWanDown)
        )
    }

    private var sortedTableRows: [PeriodTrafficRow] {
        let sinceStartTs = granularity == .daily
            ? TimeBucket.startOfDay(appState.sinceDate)
            : Int(TimeBucket.startOfMonth(appState.sinceDate).start.timeIntervalSince1970)
        let visible = rows.filter { r in
            r.startTs >= sinceStartTs || hasAnyTraffic(r.bucket)
        }
        return visible.sorted { a, b in
            let cmp: Bool
            switch sortField {
            case .period:
                cmp = a.key < b.key
            case .wanUp:
                cmp = a.bucket.wanUp != b.bucket.wanUp ? (a.bucket.wanUp < b.bucket.wanUp) : (a.key < b.key)
            case .wanDown:
                cmp = a.bucket.wanDown != b.bucket.wanDown ? (a.bucket.wanDown < b.bucket.wanDown) : (a.key < b.key)
            case .idleWanUp:
                cmp = a.bucket.idleWanUp != b.bucket.idleWanUp ? (a.bucket.idleWanUp < b.bucket.idleWanUp) : (a.key < b.key)
            case .idleWanDown:
                cmp = a.bucket.idleWanDown != b.bucket.idleWanDown ? (a.bucket.idleWanDown < b.bucket.idleWanDown) : (a.key < b.key)
            case .lanUp:
                cmp = a.bucket.lanUp != b.bucket.lanUp ? (a.bucket.lanUp < b.bucket.lanUp) : (a.key < b.key)
            case .lanDown:
                cmp = a.bucket.lanDown != b.bucket.lanDown ? (a.bucket.lanDown < b.bucket.lanDown) : (a.key < b.key)
            case .totalUp:
                cmp = a.bucket.totalUp != b.bucket.totalUp ? (a.bucket.totalUp < b.bucket.totalUp) : (a.key < b.key)
            case .totalDown:
                cmp = a.bucket.totalDown != b.bucket.totalDown ? (a.bucket.totalDown < b.bucket.totalDown) : (a.key < b.key)
            }
            return sortAscending ? cmp : !cmp
        }
    }

    private var totalBucket: TrafficBucket {
        var sum = TrafficBucket()
        for r in rows { sum.add(r.bucket) }
        return sum
    }

    private var peakRow: PeriodTrafficRow? {
        rows.max(by: { ($0.bucket.wanUp &+ $0.bucket.wanDown) < ($1.bucket.wanUp &+ $1.bucket.wanDown) })
    }

    private var rangeTitle: String {
        guard let first = rows.first, let last = rows.last else { return "—" }
        return "\(first.key) 至 \(last.key)"
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DS.Space.md) {
                headerControls
                summaryCardsRow
                chartCard
                heatmapCard

                if let snap = drilldownSnapshot {
                    TimeMachineDrilldownCard(
                        appState: appState,
                        snapshot: snap,
                        isLoading: isLoadingDrilldown,
                        onClose: {
                            withAnimation(DS.Motion.panelTransition) {
                                drilldownSnapshot = nil
                            }
                        }
                    )
                }

                tableCard
            }
            .padding(DS.Space.md)
        }
        .onAppear {
            guard !hasInjectedInitialData else { return }
            reloadHistory(flushFirst: false)
            appState.collector.flushPendingAsync {
                reloadHistory(flushFirst: false)
            }
        }
        .onChange(of: granularity) { _, _ in
            drilldownSnapshot = nil
            pageOffset = 0
            reloadHistory(flushFirst: false)
        }
        .onChange(of: pageOffset) { _, _ in
            drilldownSnapshot = nil
            reloadHistory(flushFirst: false)
        }
        .onChange(of: appState.settings.selectedLocationFilterKey) { _, _ in
            drilldownSnapshot = nil
            reloadHistory(flushFirst: false)
        }
        .onChange(of: appState.dbFlushGeneration) { _, _ in
            if pageOffset == 0 && !hasInjectedInitialData {
                reloadHistory(flushFirst: false)
            }
        }
    }

    private var headerControls: some View {
        HStack(spacing: DS.Space.sm) {
            DSSegmentedControl(
                selection: $granularity,
                options: Granularity.allCases.map { DSSegmentedOption($0, $0.rawValue) }
            )

            HStack(spacing: 4) {
                Button {
                    pageOffset += 1
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 10.5, weight: .semibold))
                        .frame(width: 26, height: 26)
                        .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous).strokeBorder(DS.Colors.cardBorder(colorScheme), lineWidth: 0.8))
                }
                .buttonStyle(.plain)
                .dsPointingHand()
                .accessibilityLabel("上一周期")
                .dsTooltip("上一周期", id: "hist_prev", preferredEdge: .bottom)

                Text(verbatim: rangeTitle)
                    .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                    .monospacedDigit()
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 6)

                Button {
                    if pageOffset > 0 { pageOffset -= 1 }
                } label: {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(pageOffset == 0 ? .tertiary : .primary)
                        .frame(width: 26, height: 26)
                        .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous).strokeBorder(DS.Colors.cardBorder(colorScheme), lineWidth: 0.8))
                }
                .buttonStyle(.plain)
                .dsPointingHand(pageOffset > 0)
                .disabled(pageOffset == 0)
                .accessibilityLabel("下一周期")
                .dsTooltip("下一周期", id: "hist_next", preferredEdge: .bottom)

                if pageOffset > 0 {
                    Button("回到最新") {
                        pageOffset = 0
                    }
                    .buttonStyle(.plain)
                    .dsPointingHand()
                    .font(DS.Typography.secondaryMedium)
                    .foregroundStyle(DS.Colors.download)
                    .padding(.leading, 4)
                }
            }

            Spacer()

            Button {
                appState.selectedDashboardSection = .report
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "doc.richtext")
                        .font(.system(size: 11, weight: .medium))
                    Text("导出流量报告")
                        .font(.system(size: 11.5, weight: .medium))
                }
                .padding(.horizontal, 10)
                .frame(height: 26)
                .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous).strokeBorder(DS.Colors.cardBorder(colorScheme), lineWidth: 0.8))
            }
            .buttonStyle(.plain)
            .dsPointingHand()
        }
    }

    private var summaryCardsRow: some View {
        let sum = totalBucket
        let activeCount = max(1, rows.filter { hasAnyTraffic($0.bucket) }.count)
        let avgWanUp = sum.wanUp / UInt64(activeCount)
        let avgWanDown = sum.wanDown / UInt64(activeCount)
        let idleUpPct = sum.wanUp > 0 ? min(100, Int(round(Double(sum.idleWanUp) / Double(sum.wanUp) * 100))) : 0
        let idleDownPct = sum.wanDown > 0 ? min(100, Int(round(Double(sum.idleWanDown) / Double(sum.wanDown) * 100))) : 0

        let avgSummary = "\(granularity == .daily ? "活跃日均" : "活跃月均") ↑\(Fmt.bytes(avgWanUp)) · ↓\(Fmt.bytes(avgWanDown))"
        let periodCompareFooter: String = {
            guard let prev = previousPeriodBucket, (prev.wanUp > 0 || prev.wanDown > 0) else {
                return avgSummary
            }
            let upPct: String = prev.wanUp > 0
                ? String(format: "%+.0f%%", (Double(sum.wanUp) - Double(prev.wanUp)) / Double(prev.wanUp) * 100.0)
                : "—"
            let dnPct: String = prev.wanDown > 0
                ? String(format: "%+.0f%%", (Double(sum.wanDown) - Double(prev.wanDown)) / Double(prev.wanDown) * 100.0)
                : "—"
            return "较上期 ↑\(upPct) · ↓\(dnPct) · \(avgSummary)"
        }()

        return DSCard(padding: 0) {
            HStack(spacing: 0) {
                symmetricSummaryCell(
                    title: "区间公网流量",
                    upBytes: sum.wanUp,
                    downBytes: sum.wanDown,
                    upTint: DS.Colors.upload,
                    downTint: DS.Colors.download,
                    footer: periodCompareFooter
                )

                historyVerticalHairline

                symmetricSummaryCell(
                    title: "区间空闲时段",
                    upBytes: sum.idleWanUp,
                    downBytes: sum.idleWanDown,
                    upTint: DS.Colors.statusNotice,
                    downTint: DS.Colors.download,
                    footer: (sum.idleWanUp > 0 || sum.idleWanDown > 0)
                        ? "占公网比例 ↑\(idleUpPct)% · ↓\(idleDownPct)%"
                        : "区间空闲时段无显著公网传输"
                )

                historyVerticalHairline

                symmetricSummaryCell(
                    title: "区间局域网传输",
                    upBytes: sum.lanUp,
                    downBytes: sum.lanDown,
                    upTint: DS.Colors.lan,
                    downTint: DS.Colors.lan.opacity(0.85),
                    footer: "免计宽带 · 未归类 ↑\(Fmt.bytes(sum.unclassifiedUp)) / ↓\(Fmt.bytes(sum.unclassifiedDown))"
                )

                historyVerticalHairline

                if let peak = peakRow, hasAnyTraffic(peak.bucket) {
                    symmetricSummaryCell(
                        title: granularity == .daily ? "最高单日 (\(peak.key))" : "最高单月 (\(peak.key))",
                        upBytes: peak.bucket.wanUp,
                        downBytes: peak.bucket.wanDown,
                        upTint: DS.Colors.upload,
                        downTint: DS.Colors.download,
                        footer: "区间接口总计 ↑\(Fmt.bytes(sum.totalUp)) · ↓\(Fmt.bytes(sum.totalDown))"
                    )
                } else {
                    symmetricSummaryCell(
                        title: "最高峰值记录",
                        upBytes: 0,
                        downBytes: 0,
                        upTint: .secondary,
                        downTint: .secondary,
                        footer: "所选区间暂无流量记录"
                    )
                }
            }
        }
    }

    private var historyVerticalHairline: some View {
        Rectangle()
            .fill(colorScheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.08))
            .frame(width: 1)
            .padding(.vertical, 12)
    }

    private func symmetricSummaryCell(
        title: String,
        upBytes: UInt64,
        downBytes: UInt64,
        upTint: Color,
        downTint: Color,
        footer: String
    ) -> some View {
        let numSize: CGFloat = appState.dashboardWindowWidth < 1100 ? 16.5 : 18
        return VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: title)
                .font(.system(size: 11, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .lineLimit(1)

            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("↑ 上传").font(.system(size: 9.5, weight: .medium)).foregroundStyle(.tertiary)
                    DSMetricBytesText(bytes: upBytes, size: numSize, color: upTint)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Divider().frame(height: 24).opacity(0.35)

                VStack(alignment: .leading, spacing: 1) {
                    Text("↓ 下载").font(.system(size: 9.5, weight: .medium)).foregroundStyle(.tertiary)
                    DSMetricBytesText(bytes: downBytes, size: numSize, color: downTint)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            Text(verbatim: footer)
                .font(DS.Typography.secondary)
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.84)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func chartPair(for b: TrafficBucket) -> (up: UInt64, down: UInt64) {
        switch chartMetric {
        case .wan:
            return (b.wanUp, b.wanDown)
        case .idle:
            return (b.idleWanUp, b.idleWanDown)
        case .lan:
            return (b.lanUp, b.lanDown)
        case .total:
            return (max(b.totalUp, b.wanUp &+ b.lanUp), max(b.totalDown, b.wanDown &+ b.lanDown))
        }
    }

    private var chartCard: some View {
        DSCard(padding: DS.Space.md) {
            VStack(alignment: .leading, spacing: DS.Space.sm) {
                HStack(spacing: DS.Space.sm) {
                    Text("\(granularity.rawValue)\(chartMetric.rawValue)趋势")
                        .font(DS.Typography.sectionTitle)
                        .lineLimit(1)
                    if appState.dashboardWindowWidth >= 1060 {
                        Text("点击柱状图查看对应时段明细")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                    Spacer()

                    DSSegmentedControl(
                        selection: $chartMetric,
                        options: HistoryChartMetric.allCases.map { DSSegmentedOption($0, $0.rawValue) },
                        height: 24,
                        fontSize: 10.5,
                        horizontalPadding: 7.5
                    )

                    HStack(spacing: DS.Space.sm) {
                        HStack(spacing: 4) {
                            Circle().fill(chartMetric == .lan ? DS.Colors.lan : DS.Colors.upload).frame(width: 7, height: 7)
                            Text("上传").font(DS.Typography.secondary).foregroundStyle(.secondary)
                        }
                        HStack(spacing: 4) {
                            Circle().fill(DS.Colors.download).frame(width: 7, height: 7)
                            Text("下载").font(DS.Typography.secondary).foregroundStyle(.secondary)
                        }
                    }
                    .fixedSize()
                }
                .frame(height: 24)

                Chart {
                    ForEach(rows) { r in
                        let pair = chartPair(for: r.bucket)
                        let isHighlighted: Bool = {
                            if let hr = hoveredRow { return hr.id == r.id }
                            if let snap = drilldownSnapshot { return snap.title.contains(r.key) }
                            return true
                        }()
                        let barOpacity: Double = isHighlighted ? 1.0 : 0.36
                        BarMark(
                            x: .value("周期", r.label),
                            y: .value("字节", Double(pair.up))
                        )
                        .foregroundStyle(chartMetric == .lan ? AnyShapeStyle(DS.Colors.lan) : AnyShapeStyle(DS.Colors.uploadGradient))
                        .opacity(barOpacity)
                        .position(by: .value("类型", "上传"))
                        .cornerRadius(3.5)

                        BarMark(
                            x: .value("周期", r.label),
                            y: .value("字节", Double(pair.down))
                        )
                        .foregroundStyle(DS.Colors.downloadChartGradient)
                        .opacity(barOpacity)
                        .position(by: .value("类型", "下载"))
                        .cornerRadius(3.5)
                    }
                }
                .animation(.spring(response: 0.28, dampingFraction: 0.84), value: hoveredRow?.id)
                .animation(.spring(response: 0.42, dampingFraction: 0.82), value: chartMetric)
                .animation(.spring(response: 0.42, dampingFraction: 0.82), value: rows.map(\.key))
                .chartYAxis {
                    AxisMarks(position: .leading, values: .automatic(desiredCount: 4)) { value in
                        AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5, dash: [3, 3]))
                            .foregroundStyle(DS.Colors.chartGrid)
                        AxisValueLabel {
                            if let v = value.as(Double.self) {
                                Text(verbatim: Fmt.bytes(v))
                                    .font(DS.Typography.monoCaption)
                                    .monospacedDigit()
                                    .frame(width: 56, alignment: .trailing)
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
                                .dsPointingHand()
                                .onContinuousHover { phase in
                                    if DSScrollActivityMonitor.shared.isLiveScrolling {
                                        if hoveredRow != nil {
                                            hoveredRow = nil
                                        }
                                        return
                                    }
                                    switch phase {
                                    case .active(let loc):
                                        var next: PeriodTrafficRow? = nil
                                        if let plotFrame = proxy.plotFrame {
                                            let plotRect = geo[plotFrame]
                                            let x = loc.x - plotRect.origin.x
                                            if x >= -4 && x <= plotRect.width + 4,
                                               let label: String = proxy.value(atX: min(max(0, x), plotRect.width)) {
                                                next = rows.first(where: { $0.label == label })
                                            }
                                        }
                                        if hoveredRow?.id != next?.id {
                                            hoveredRow = next
                                        }
                                    case .ended:
                                        if hoveredRow != nil {
                                            hoveredRow = nil
                                        }
                                    }
                                }
                                .onTapGesture {
                                    if let hr = hoveredRow {
                                        triggerPeriodDrilldown(hr)
                                    }
                                }

                            if let hr = hoveredRow, let plotFrame = proxy.plotFrame {
                                let pair = chartPair(for: hr.bucket)
                                let plotRect = geo[plotFrame]
                                let anchorX = proxy.position(forX: hr.label) ?? (plotRect.width / 2)
                                DSPlotFloatingTooltip(
                                    plotRect: plotRect,
                                    anchorX: anchorX,
                                    chipWidth: DSChartTooltipChip.Style.regular.totalWidth,
                                    chipHeight: DSChartTooltipChip.Style.regular.height
                                ) {
                                    DSChartTooltipChip(
                                        title: hr.key,
                                        uploadText: Fmt.bytes(pair.up),
                                        downloadText: Fmt.bytes(pair.down),
                                        style: .regular
                                    )
                                }
                            }
                        }
                    }
                }
                .frame(height: 168)
            }
        }
    }

    // MARK: - A8 最近 4 周「星期 × 小时」7×24 多维流量热力图

    private var heatmapCard: some View {
        let maxCell = max(1, heatmapCells.map { heatmapMetric.value(in: $0.bucket) }.max() ?? 1)
        let activeTint = heatmapMetric.tint

        return DSCard(padding: DS.Space.md) {
            VStack(alignment: .leading, spacing: DS.Space.sm) {
                HStack(alignment: .center, spacing: DS.Space.xs) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(pageOffset == 0 ? "近 4 周时段分布热力图" : "所选周期截止前 4 周时段分布热力图")
                            .font(DS.Typography.sectionTitle)
                            .lineLimit(1)
                        Text("支持切换公网上传/下载、空闲时段、局域网与总流量，点击任意热力格可下钻查看明细")
                            .font(DS.Typography.secondary)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: DS.Space.xs)

                    DSSegmentedControl(
                        selection: $heatmapMetric,
                        options: HeatmapMetric.allCases.map { DSSegmentedOption($0, $0.rawValue) },
                        height: 24,
                        fontSize: 10.5,
                        horizontalPadding: 6.5
                    )

                    HStack(spacing: 4) {
                        Text("低").font(.system(size: 10)).foregroundStyle(.secondary)
                        ForEach([0.12, 0.34, 0.60, 0.88], id: \.self) { op in
                            RoundedRectangle(cornerRadius: 2.5)
                                .fill(activeTint.opacity(op))
                                .frame(width: 10, height: 10)
                        }
                        Text("高").font(.system(size: 10)).foregroundStyle(.secondary)
                    }
                    .fixedSize()
                }
                .frame(height: 36)

                VStack(spacing: 3) {
                    // 顶部 00..23 时刻度
                    HStack(spacing: 3) {
                        Spacer().frame(width: 32)
                        ForEach(0..<24, id: \.self) { hr in
                            Text(hr % 2 == 0 ? String(format: "%02d", hr) : "")
                                .font(.system(size: 8.5, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity)
                        }
                    }

                    HStack(alignment: .top, spacing: 3) {
                        VStack(spacing: 3) {
                            ForEach(0..<7, id: \.self) { w in
                                Text(verbatim: Self.weekdayLabels[w])
                                    .font(.system(size: 10, weight: .medium))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 32, height: 16, alignment: .leading)
                            }
                        }

                        Canvas { ctx, size in
                            let cols = 24
                            let rowsCount = 7
                            let gap: CGFloat = 3
                            let cellW = max(2, (size.width - CGFloat(cols - 1) * gap) / CGFloat(cols))
                            let cellH: CGFloat = 16
                            let minFloor = 65_536.0
                            let den = max(0.3, log10(max(2.0, Double(maxCell) / minFloor + 1.0)))
                            let emptyColor = DS.Colors.subtleFill(colorScheme)

                            for w in 0..<rowsCount {
                                let y = CGFloat(w) * (cellH + gap)
                                for h in 0..<cols {
                                    let idx = w * 24 + h
                                    let bytes = idx < heatmapCells.count ? heatmapMetric.value(in: heatmapCells[idx].bucket) : 0
                                    let x = CGFloat(h) * (cellW + gap)
                                    let rect = CGRect(x: x, y: y, width: cellW, height: cellH)
                                    let path = Path(roundedRect: rect, cornerRadius: 3)

                                    if bytes == 0 {
                                        ctx.fill(path, with: .color(emptyColor))
                                    } else {
                                        let num = log10(max(1.0, Double(bytes) / minFloor + 1.0))
                                        let logNorm = min(1.0, max(0.08, num / den))
                                        ctx.fill(path, with: .color(activeTint.opacity(0.20 + 0.75 * logNorm)))
                                    }

                                    if let hc = hoveredHeatCell, hc.weekday == w && hc.hour == h {
                                        ctx.stroke(
                                            Path(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), cornerRadius: 2.5),
                                            with: .color(Color.primary.opacity(0.55)),
                                            lineWidth: 1
                                        )
                                    }
                                }
                            }
                        }
                        .frame(maxWidth: .infinity)
                        .frame(height: 7 * 16 + 6 * 3)
                        .contentShape(Rectangle())
                        .dsPointingHand()
                        .onContinuousHover { phase in
                            if DSScrollActivityMonitor.shared.isLiveScrolling {
                                if hoveredHeatCell != nil {
                                    hoveredHeatCell = nil
                                }
                                return
                            }
                            switch phase {
                            case .active(let loc):
                                let gridW = max(1, heatmapGridWidth)
                                guard loc.x >= 0, loc.x <= gridW, loc.y >= 0, loc.y < 133 else {
                                    if hoveredHeatCell != nil { hoveredHeatCell = nil }
                                    return
                                }
                                let h = min(23, max(0, Int((loc.x / gridW) * 24.0)))
                                let w = min(6, max(0, Int(loc.y / 19.0)))
                                let idx = w * 24 + h
                                let nextCell = idx < heatmapCells.count
                                    ? heatmapCells[idx]
                                    : HeatmapCell(weekday: w, hour: h, wanUpBytes: 0)
                                if hoveredHeatCell?.id != nextCell.id {
                                    hoveredHeatCell = nextCell
                                }
                            case .ended:
                                if hoveredHeatCell != nil {
                                    hoveredHeatCell = nil
                                }
                            }
                        }
                        .background(
                            GeometryReader { gridGeo in
                                Color.clear
                                    .onAppear {
                                        if gridGeo.size.width > 10 {
                                            heatmapGridWidth = gridGeo.size.width
                                        }
                                    }
                                    .onChange(of: gridGeo.size.width) { _, newW in
                                        if newW > 10 && abs(heatmapGridWidth - newW) > 0.5 {
                                            heatmapGridWidth = newW
                                        }
                                    }
                            }
                        )
                        .onTapGesture {
                            if let cell = hoveredHeatCell {
                                triggerHeatmapCellDrilldown(cell)
                            }
                        }
                    }
                }
                .overlay {
                    GeometryReader { geo in
                        if let hc = hoveredHeatCell {
                            let labelColW: CGFloat = 35
                            let gridW = max(1, geo.size.width - labelColW)
                            let cellW = gridW / 24.0
                            let anchorX = (CGFloat(min(23, max(0, hc.hour))) + 0.5) * cellW
                            let headerH: CGFloat = 14
                            let rowH: CGFloat = 19
                            let anchorY = (CGFloat(min(6, max(0, hc.weekday))) + 0.5) * rowH
                            let wd = Self.weekdayLabels[min(6, max(0, hc.weekday))]
                            let plotRect = CGRect(
                                x: labelColW,
                                y: headerH,
                                width: gridW,
                                height: max(26, geo.size.height - headerH)
                            )
                            let val = heatmapMetric.value(in: hc.bucket)
                            let valStr = "\(heatmapMetric.prefixSymbol)\(Fmt.bytes(val))"

                            DSPlotFloatingTooltip(
                                plotRect: plotRect,
                                anchorX: anchorX,
                                anchorY: anchorY,
                                chipWidth: 218,
                                chipHeight: 22
                            ) {
                                DSSingleMetricTooltipChip(
                                    title: String(format: "%@ %02d:00–%02d:59", wd, hc.hour, hc.hour),
                                    valueText: valStr,
                                    width: 218,
                                    height: 22,
                                    accent: activeTint
                                )
                            }
                        }
                    }
                }
            }
        }
    }

    private var tableCard: some View {
        let displayRows = sortedTableRows
        return DSCard(padding: 0) {
            VStack(spacing: 0) {
                HStack(spacing: 6) {
                    historySortHeaderButton(title: granularity == .daily ? "日期" : "月份", field: .period, alignLeading: true)
                        .frame(width: 96, alignment: .leading)
                    historySortHeaderButton(title: "公网 ↑", field: .wanUp)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                    historySortHeaderButton(title: "公网 ↓", field: .wanDown)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                    historySortHeaderButton(title: "空闲 ↑", field: .idleWanUp)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                    historySortHeaderButton(title: "空闲 ↓", field: .idleWanDown)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                    historySortHeaderButton(title: "局域网 ↑", field: .lanUp)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                    historySortHeaderButton(title: "局域网 ↓", field: .lanDown)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                    historySortHeaderButton(title: "接口总 ↑", field: .totalUp)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                    historySortHeaderButton(title: "接口总 ↓", field: .totalDown)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
                .padding(.horizontal, DS.Space.md)
                .frame(height: 34)
                .background(DS.Colors.subtleFill(colorScheme))

                Divider()

                if displayRows.isEmpty {
                    DSEmptyStateView(
                        symbol: "calendar.badge.clock",
                        title: "所选周期暂无历史流量记录",
                        message: "保持 NetMeter 运行后，将按天自动累计公网、局域网与空闲时段流量。"
                    )
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 16)
                } else {
                    ForEach(Array(displayRows.enumerated()), id: \.element.id) { idx, r in
                        if idx > 0 {
                            Divider().opacity(0.35)
                        }
                        Button {
                            triggerPeriodDrilldown(r)
                        } label: {
                            HStack(spacing: 6) {
                                Text(verbatim: r.key)
                                    .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                                    .monospacedDigit()
                                    .foregroundStyle(.primary)
                                    .frame(width: 96, alignment: .leading)

                                DSTableBytesText(bytes: r.bucket.wanUp, color: DS.Colors.upload)
                                    .frame(maxWidth: .infinity, alignment: .trailing)

                                DSTableBytesText(bytes: r.bucket.wanDown, color: DS.Colors.download, weight: .medium)
                                    .frame(maxWidth: .infinity, alignment: .trailing)

                                DSTableBytesText(bytes: r.bucket.idleWanUp, color: DS.Colors.statusNotice, weight: .medium)
                                    .frame(maxWidth: .infinity, alignment: .trailing)

                                DSTableBytesText(bytes: r.bucket.idleWanDown, color: DS.Colors.download.opacity(0.85), weight: .regular)
                                    .frame(maxWidth: .infinity, alignment: .trailing)

                                DSTableBytesText(bytes: r.bucket.lanUp, color: DS.Colors.lan, weight: .medium)
                                    .frame(maxWidth: .infinity, alignment: .trailing)

                                DSTableBytesText(bytes: r.bucket.lanDown, color: DS.Colors.lan.opacity(0.85), weight: .regular)
                                    .frame(maxWidth: .infinity, alignment: .trailing)

                                DSTableBytesText(bytes: r.bucket.totalUp, color: .primary, weight: .medium)
                                    .frame(maxWidth: .infinity, alignment: .trailing)

                                DSTableBytesText(bytes: r.bucket.totalDown, color: .secondary, weight: .regular)
                                    .frame(maxWidth: .infinity, alignment: .trailing)
                            }
                            .padding(.horizontal, DS.Space.md)
                            .frame(height: 34)
                            .background(idx % 2 == 1 ? DS.Colors.subtleFill(colorScheme).opacity(0.38) : Color.clear)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .dsPointingHand()
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: DS.Radius.card, style: .continuous))
        }
    }

    private func historySortHeaderButton(title: String, field: HistorySortField, alignLeading: Bool = false) -> some View {
        let isActive = (sortField == field)
        return Button {
            if sortField == field {
                sortAscending.toggle()
            } else {
                sortField = field
                sortAscending = false
            }
        } label: {
            HStack(spacing: 2.5) {
                if !alignLeading { Spacer(minLength: 0) }
                Text(verbatim: title)
                    .font(.system(size: 10.5, weight: isActive ? .bold : .semibold))
                    .foregroundStyle(isActive ? Color.primary : Color.secondary)
                    .lineLimit(1)
                if isActive {
                    Image(systemName: sortAscending ? "chevron.up" : "chevron.down")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(DS.Colors.download)
                }
                if alignLeading { Spacer(minLength: 0) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .dsPointingHand()
    }

    private func reloadHistory(flushFirst: Bool) {
        reloadSeq &+= 1
        let seq = reloadSeq
        if rows.isEmpty { isLoadingHistory = true }
        let curGranularity = granularity
        let curOffset = pageOffset
        let loc = appState.locationFilter

        let runQuery: @MainActor @Sendable () -> Void = {
            guard reloadSeq == seq else { return }
            let cal = Calendar.current
            let now = Date()

            switch curGranularity {
            case .daily:
                let pageDays = 14
                let endDay = cal.date(byAdding: .day, value: -(curOffset * pageDays), to: cal.startOfDay(for: now)) ?? now
                let startDay = cal.date(byAdding: .day, value: -(pageDays - 1), to: endDay) ?? endDay
                let startTs = TimeBucket.startOfDay(startDay)
                let endTs = TimeBucket.endOfDay(endDay)

                // 热力图跟随当前翻页截止日期联动，不再写死当前系统时间
                let heatAnchor = curOffset == 0 ? now : Date(timeIntervalSince1970: TimeInterval(endTs - 1))
                currentHeatmapAnchor = heatAnchor
                appState.db.query4WeekHeatmapAsync(now: heatAnchor, locationFilter: loc) { cells in
                    guard reloadSeq == seq else { return }
                    heatmapCells = cells
                }

                // 同步查询紧邻上一周期（前 14 天）用于区间环比
                let prevEndDay = cal.date(byAdding: .day, value: -1, to: startDay) ?? startDay
                let prevStartDay = cal.date(byAdding: .day, value: -(pageDays - 1), to: prevEndDay) ?? prevEndDay
                appState.db.queryHourlyTotalsAsync(from: TimeBucket.startOfDay(prevStartDay), to: TimeBucket.endOfDay(prevEndDay), locationFilter: loc) { prevHourly in
                    guard reloadSeq == seq else { return }
                    var total = TrafficBucket()
                    for b in prevHourly.values { total.add(b) }
                    previousPeriodBucket = total
                }

                appState.db.queryHourlyTotalsAsync(from: startTs, to: endTs, locationFilter: loc) { hourlyMap in
                    guard reloadSeq == seq else { return }
                    isLoadingHistory = false
                    var map: [String: (ts: Int, b: TrafficBucket)] = [:]
                    var ordered: [String] = []
                    var cur = startDay
                    while cur <= endDay {
                        let k = Fmt.dayKeyFormatter.string(from: cur)
                        map[k] = (TimeBucket.startOfDay(cur), TrafficBucket())
                        ordered.append(k)
                        cur = cal.date(byAdding: .day, value: 1, to: cur) ?? endDay.addingTimeInterval(86400)
                    }
                    for (hTs, b) in hourlyMap {
                        let k = Fmt.dayKeyFormatter.string(from: Date(timeIntervalSince1970: TimeInterval(hTs)))
                        if var entry = map[k] {
                            entry.b.add(b)
                            map[k] = entry
                        }
                    }
                    if curOffset == 0 {
                        let todayKey = Fmt.dayKeyFormatter.string(from: now)
                        if var entry = map[todayKey] {
                            entry.b = Self.mergeLiveBucketIfGreater(dbBucket: entry.b, liveBucket: appState.todayBucket)
                            map[todayKey] = entry
                        }
                    }
                    rows = ordered.compactMap { k in
                        guard let e = map[k] else { return nil }
                        return PeriodTrafficRow(key: k, label: String(k.dropFirst(5)), startTs: e.ts, bucket: e.b)
                    }
                }

            case .monthly:
                let pageMonths = 12
                let comps = cal.dateComponents([.year, .month], from: now)
                let curMonthStart = cal.date(from: comps) ?? now
                let endMonth = cal.date(byAdding: .month, value: -(curOffset * pageMonths), to: curMonthStart) ?? curMonthStart
                let startMonth = cal.date(byAdding: .month, value: -(pageMonths - 1), to: endMonth) ?? endMonth
                let afterEndMonth = cal.date(byAdding: .month, value: 1, to: endMonth) ?? endMonth

                let heatAnchor = curOffset == 0 ? now : afterEndMonth.addingTimeInterval(-1)
                currentHeatmapAnchor = heatAnchor
                appState.db.query4WeekHeatmapAsync(now: heatAnchor, locationFilter: loc) { cells in
                    guard reloadSeq == seq else { return }
                    heatmapCells = cells
                }

                let prevStartMonth = cal.date(byAdding: .month, value: -pageMonths, to: startMonth) ?? startMonth
                appState.db.queryHourlyTotalsAsync(
                    from: Int(prevStartMonth.timeIntervalSince1970),
                    to: Int(startMonth.timeIntervalSince1970),
                    locationFilter: loc
                ) { prevHourly in
                    guard reloadSeq == seq else { return }
                    var total = TrafficBucket()
                    for b in prevHourly.values { total.add(b) }
                    previousPeriodBucket = total
                }

                appState.db.queryHourlyTotalsAsync(
                    from: Int(startMonth.timeIntervalSince1970),
                    to: Int(afterEndMonth.timeIntervalSince1970),
                    locationFilter: loc
                ) { hourlyMap in
                    guard reloadSeq == seq else { return }
                    isLoadingHistory = false
                    var map: [String: (ts: Int, b: TrafficBucket)] = [:]
                    var ordered: [String] = []
                    var cur = startMonth
                    while cur <= endMonth {
                        let k = Fmt.monthKeyFormatter.string(from: cur)
                        map[k] = (Int(cur.timeIntervalSince1970), TrafficBucket())
                        ordered.append(k)
                        cur = cal.date(byAdding: .month, value: 1, to: cur) ?? afterEndMonth
                    }
                    for (hTs, b) in hourlyMap {
                        let k = Fmt.monthKeyFormatter.string(from: Date(timeIntervalSince1970: TimeInterval(hTs)))
                        if var entry = map[k] {
                            entry.b.add(b)
                            map[k] = entry
                        }
                    }
                    if curOffset == 0 {
                        let curMonthKey = Fmt.monthKeyFormatter.string(from: now)
                        if var entry = map[curMonthKey] {
                            entry.b = Self.mergeLiveBucketIfGreater(dbBucket: entry.b, liveBucket: appState.currentMonthBucket)
                            map[curMonthKey] = entry
                        }
                    }
                    rows = ordered.compactMap { k in
                        guard let e = map[k] else { return nil }
                        return PeriodTrafficRow(key: k, label: String(k.dropFirst(2)), startTs: e.ts, bucket: e.b)
                    }
                }
            }
        }

        if flushFirst {
            appState.collector.flushPendingAsync { runQuery() }
        } else {
            runQuery()
        }
    }

    private func triggerPeriodDrilldown(_ row: PeriodTrafficRow) {
        let cal = Calendar.current
        let startDate = Date(timeIntervalSince1970: TimeInterval(row.startTs))
        let endTs: Int = {
            if granularity == .daily {
                return row.startTs + 86400
            } else {
                let nextMonth = cal.date(byAdding: .month, value: 1, to: startDate) ?? startDate.addingTimeInterval(30 * 86400)
                return Int(nextMonth.timeIntervalSince1970)
            }
        }()

        let title = "\(row.key) 流量明细"
        isLoadingDrilldown = true
        drilldownSnapshot = Database.TimeMachineDrilldownSnapshot(
            id: "hist_row_\(row.key)",
            title: title,
            subtitle: "正在加载该周期内的应用与访问去向…",
            bucket: row.bucket,
            topApps: [],
            topDestinations: []
        )

        appState.db.queryTimeMachineSlotAsync(
            slotId: "hist_row_\(row.key)",
            title: title,
            subtitle: granularity == .daily ? "当日主要公网应用与访问去向" : "当月累计主要公网应用与访问去向",
            from: row.startTs,
            to: endTs,
            locationFilter: appState.locationFilter,
            categoryOverrides: appState.settings.appCategoryOverrides
        ) { snap in
            withAnimation(DS.Motion.panelTransition) {
                drilldownSnapshot = snap
                isLoadingDrilldown = false
            }
        }
    }

    private func triggerHeatmapCellDrilldown(_ cell: HeatmapCell) {
        let wdName = Self.weekdayLabels[min(6, max(0, cell.weekday))]
        let title = String(format: "%@ %02d:00–%02d:59 流量明细", wdName, cell.hour, cell.hour)
        isLoadingDrilldown = true
        drilldownSnapshot = Database.TimeMachineDrilldownSnapshot(
            id: "heat_\(cell.weekday)_\(cell.hour)",
            title: title,
            subtitle: "正在汇总近 4 周同时段的流量记录…",
            bucket: cell.bucket,
            topApps: [],
            topDestinations: []
        )

        appState.db.queryHeatmapCellDrilldownAsync(
            weekday: cell.weekday,
            hour: cell.hour,
            weekdayName: wdName,
            now: currentHeatmapAnchor,
            locationFilter: appState.locationFilter,
            categoryOverrides: appState.settings.appCategoryOverrides
        ) { snap in
            withAnimation(DS.Motion.panelTransition) {
                drilldownSnapshot = snap
                isLoadingDrilldown = false
            }
        }
    }
}
