import Charts
import SwiftUI

/// B2 & A6 & A8 历史趋势与账单页：按日/按月柱状图 + 最近 4 周 7×24 公网上传热力图 + 明细表格 + 一键「生成报告」按钮
struct HistoryPageView: View {
    @ObservedObject var appState: AppState
    @Environment(\.colorScheme) private var colorScheme

    enum Granularity: String, CaseIterable, Identifiable {
        case daily = "按日"
        case monthly = "按月"
        var id: String { rawValue }
    }

    private static let weekdayLabels = ["周一", "周二", "周三", "周四", "周五", "周六", "周日"]

    @State private var granularity: Granularity = .daily
    @State private var pageOffset: Int = 0
    @State private var rows: [PeriodTrafficRow]
    @State private var heatmapCells: [HeatmapCell]
    @State private var hoveredRow: PeriodTrafficRow?
    @State private var hoveredHeatCell: HeatmapCell?
    @State private var sortOrder: [KeyPathComparator<PeriodTrafficRow>] = [
        .init(\.key, order: .reverse)
    ]

    init(
        appState: AppState,
        initialRows: [PeriodTrafficRow] = [],
        initialHeatmapCells: [HeatmapCell] = [],
        initialHoveredRow: PeriodTrafficRow? = nil,
        initialHoveredHeatCell: HeatmapCell? = nil
    ) {
        self.appState = appState
        _rows = State(initialValue: initialRows)
        _heatmapCells = State(initialValue: initialHeatmapCells)
        _hoveredRow = State(initialValue: initialHoveredRow)
        _hoveredHeatCell = State(initialValue: initialHoveredHeatCell)
    }

    private var sortedTableRows: [PeriodTrafficRow] {
        let sinceStartTs = granularity == .daily
            ? TimeBucket.startOfDay(appState.sinceDate)
            : Int(TimeBucket.startOfMonth(appState.sinceDate).start.timeIntervalSince1970)
        let visible = rows.filter { r in
            r.startTs >= sinceStartTs || r.bucket.totalUp > 0 || r.bucket.totalDown > 0
        }
        return visible.sorted(using: sortOrder)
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
                tableCard
            }
            .padding(DS.Space.md)
        }
        .onAppear {
            reloadHistory(flushFirst: false)
            appState.collector.flushPendingAsync {
                reloadHistory(flushFirst: false)
            }
        }
        .onChange(of: granularity) { _, _ in
            pageOffset = 0
            reloadHistory(flushFirst: false)
        }
        .onChange(of: pageOffset) { _, _ in
            reloadHistory(flushFirst: false)
        }
        .onChange(of: appState.settings.selectedLocationFilterKey) { _, _ in
            reloadHistory(flushFirst: false)
        }
        .onChange(of: appState.dbFlushGeneration) { _, _ in
            if pageOffset == 0 {
                reloadHistory(flushFirst: false)
            }
        }
    }

    private var headerControls: some View {
        HStack(spacing: DS.Space.sm) {
            Picker("", selection: $granularity) {
                ForEach(Granularity.allCases) { g in
                    Text(g.rawValue).tag(g)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 140)

            HStack(spacing: 6) {
                Button {
                    pageOffset += 1
                } label: {
                    Image(systemName: "chevron.left")
                        .frame(width: 24, height: 22)
                }
                .dsTooltip("更早周期", id: "hist_prev", preferredEdge: .bottom)

                Text(verbatim: rangeTitle)
                    .font(DS.Typography.monoSmall)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 4)

                Button {
                    if pageOffset > 0 { pageOffset -= 1 }
                } label: {
                    Image(systemName: "chevron.right")
                        .frame(width: 24, height: 22)
                }
                .disabled(pageOffset == 0)
                .dsTooltip("更新周期", id: "hist_next", preferredEdge: .bottom)

                if pageOffset > 0 {
                    Button("回到最新") {
                        pageOffset = 0
                    }
                    .font(DS.Typography.secondary)
                }
            }

            Spacer()

            // A6 历史页「生成报告」按钮
            Button {
                appState.sharedTimeRange = granularity == .monthly ? .billingCycle : .last30Days
                appState.selectedDashboardSection = .report
            } label: {
                Label("生成报告", systemImage: "doc.richtext")
                    .font(.system(size: 12, weight: .semibold))
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.regular)
        }
    }

    private var summaryCardsRow: some View {
        let sum = totalBucket
        let activeCount = max(1, rows.filter { $0.bucket.totalUp > 0 || $0.bucket.totalDown > 0 }.count)
        let avgWanUp = sum.wanUp / UInt64(activeCount)

        return LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: DS.Space.sm), count: 3), spacing: DS.Space.sm) {
            DSCard(padding: DS.Space.md, hoverable: true) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("所选区间公网上传合计")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                    DSMetricBytesText(bytes: sum.wanUp, size: 21, color: DS.Colors.upload, prefix: "↑")
                    Text(verbatim: "公网下载 \(Fmt.bytes(sum.wanDown)) · 空闲上传 \(Fmt.bytes(sum.idleWanUp))")
                        .font(DS.Typography.secondary)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            DSCard(padding: DS.Space.md, hoverable: true) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(granularity == .daily ? "活跃日均公网上传" : "活跃月均公网上传")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                    DSMetricBytesText(bytes: avgWanUp, size: 21, color: DS.Colors.upload, prefix: "↑")
                    Text(verbatim: "局域网合计 ↑ \(Fmt.bytes(sum.lanUp)) · 未归类 ↑ \(Fmt.bytes(sum.unclassifiedUp))")
                        .font(DS.Typography.secondary)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            DSCard(padding: DS.Space.md, hoverable: true) {
                VStack(alignment: .leading, spacing: 4) {
                    if let peak = peakRow, (peak.bucket.wanUp > 0 || peak.bucket.wanDown > 0) {
                        Text(verbatim: granularity == .daily ? "峰值日 (\(peak.key))" : "峰值月 (\(peak.key))")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                        DSMetricBytesText(bytes: peak.bucket.wanUp, size: 21, color: DS.Colors.upload, prefix: "↑")
                        Text(verbatim: "当日下载 \(Fmt.bytes(peak.bucket.wanDown)) · 网卡总上传 \(Fmt.bytes(peak.bucket.totalUp))")
                            .font(DS.Typography.secondary)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    } else {
                        Text("峰值记录")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                        DSMetricBytesText(bytes: 0, size: 21, color: .secondary)
                        Text("所选区间暂无公网流量")
                            .font(DS.Typography.secondary)
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var chartCard: some View {
        DSCard(padding: DS.Space.md) {
            VStack(alignment: .leading, spacing: DS.Space.sm) {
                HStack {
                    Text("\(granularity.rawValue)公网上/下行对比")
                        .font(DS.Typography.sectionTitle)
                        .lineLimit(1)
                    Spacer()
                    HStack(spacing: DS.Space.sm) {
                        HStack(spacing: 4) {
                            Circle().fill(DS.Colors.upload).frame(width: 7, height: 7)
                            Text("公网上传").font(DS.Typography.secondary).foregroundStyle(.secondary)
                        }
                        HStack(spacing: 4) {
                            Circle().fill(DS.Colors.download).frame(width: 7, height: 7)
                            Text("公网下载").font(DS.Typography.secondary).foregroundStyle(.secondary)
                        }
                    }
                    .fixedSize()
                }
                .frame(height: 22)

                Chart {
                    ForEach(rows) { r in
                        BarMark(
                            x: .value("周期", r.label),
                            y: .value("字节", Double(r.bucket.wanUp))
                        )
                        .foregroundStyle(DS.Colors.uploadGradient)
                        .position(by: .value("类型", "公网上传"))
                        .cornerRadius(3)

                        BarMark(
                            x: .value("周期", r.label),
                            y: .value("字节", Double(r.bucket.wanDown))
                        )
                        .foregroundStyle(DS.Colors.downloadGradient)
                        .position(by: .value("类型", "公网下载"))
                        .cornerRadius(3)
                    }

                    if let hr = hoveredRow {
                        RuleMark(x: .value("悬停", hr.label))
                            .foregroundStyle(Color.secondary.opacity(0.4))
                            .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
                    }
                }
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
                                .onContinuousHover { phase in
                                    switch phase {
                                    case .active(let loc):
                                        if let plotFrame = proxy.plotFrame {
                                            let plotRect = geo[plotFrame]
                                            let x = loc.x - plotRect.origin.x
                                            if x >= -4 && x <= plotRect.width + 4,
                                               let label: String = proxy.value(atX: min(max(0, x), plotRect.width)) {
                                                hoveredRow = rows.first(where: { $0.label == label })
                                            } else {
                                                hoveredRow = nil
                                            }
                                        }
                                    case .ended:
                                        hoveredRow = nil
                                    }
                                }

                            if let hr = hoveredRow, let plotFrame = proxy.plotFrame {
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
                                        uploadText: Fmt.bytes(hr.bucket.wanUp),
                                        downloadText: Fmt.bytes(hr.bucket.wanDown),
                                        style: .regular
                                    )
                                }
                            }
                        }
                    }
                }
                .frame(height: 165)
            }
        }
    }

    // MARK: - A8 最近 4 周「星期 × 小时」7×24 公网上传热力图（头部恒定不变，悬停气泡浮动钳制于网格内）

    private var heatmapCard: some View {
        let maxCell = max(1, heatmapCells.map(\.wanUpBytes).max() ?? 1)

        return DSCard(padding: DS.Space.md) {
            VStack(alignment: .leading, spacing: DS.Space.sm) {
                HStack(alignment: .center) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("最近 4 周 7×24 公网上传热力图")
                            .font(DS.Typography.sectionTitle)
                            .lineLimit(1)
                        Text("按星期与整点时段聚合近 28 天公网上传，快速识别凌晨定时备份或周期性同步规律")
                            .font(DS.Typography.secondary)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: DS.Space.xs)
                    HStack(spacing: 4) {
                        Text("低").font(.system(size: 10)).foregroundStyle(.secondary)
                        ForEach([0.08, 0.28, 0.55, 0.85], id: \.self) { op in
                            RoundedRectangle(cornerRadius: 2.5)
                                .fill(DS.Colors.upload.opacity(op))
                                .frame(width: 11, height: 11)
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

                    ForEach(0..<7, id: \.self) { w in
                        HStack(spacing: 3) {
                            Text(verbatim: Self.weekdayLabels[w])
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(.secondary)
                                .frame(width: 32, alignment: .leading)

                            ForEach(0..<24, id: \.self) { h in
                                let idx = w * 24 + h
                                let cell = idx < heatmapCells.count ? heatmapCells[idx] : HeatmapCell(weekday: w, hour: h, wanUpBytes: 0)
                                let ratio = cell.wanUpBytes > 0 ? (Double(cell.wanUpBytes) / Double(maxCell)) : 0
                                let fillColor: Color = cell.wanUpBytes == 0
                                    ? DS.Colors.subtleFill(colorScheme)
                                    : DS.Colors.upload.opacity(0.18 + 0.82 * pow(ratio, 0.65))

                                RoundedRectangle(cornerRadius: 3, style: .continuous)
                                    .fill(fillColor)
                                    .frame(maxWidth: .infinity)
                                    .frame(height: 16)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 3, style: .continuous)
                                            .strokeBorder(hoveredHeatCell?.id == cell.id ? Color.primary.opacity(0.55) : Color.clear, lineWidth: 1)
                                    )
                                    .onHover { inside in
                                        if inside {
                                            hoveredHeatCell = cell
                                        } else if hoveredHeatCell?.id == cell.id {
                                            hoveredHeatCell = nil
                                        }
                                    }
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

                            DSPlotFloatingTooltip(
                                plotRect: plotRect,
                                anchorX: anchorX,
                                anchorY: anchorY,
                                chipWidth: 208,
                                chipHeight: 22
                            ) {
                                DSSingleMetricTooltipChip(
                                    title: String(format: "%@ %02d:00–%02d:59", wd, hc.hour, hc.hour),
                                    valueText: "↑\(Fmt.bytes(hc.wanUpBytes))",
                                    width: 208,
                                    height: 22,
                                    accent: DS.Colors.upload
                                )
                            }
                        }
                    }
                }
            }
        }
    }

    private var tableCard: some View {
        DSCard(padding: 0) {
            Table(sortedTableRows, sortOrder: $sortOrder) {
                TableColumn("日期", value: \.key) { r in
                    Text(verbatim: r.key)
                        .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                }
                .width(min: 86, ideal: 102, max: 140)

                TableColumn("公网 ↑", value: \.bucket.wanUp) { r in
                    Text(verbatim: Fmt.bytes(r.bucket.wanUp))
                        .font(.system(size: 11.5, weight: r.bucket.wanUp > 0 ? .semibold : .regular, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(r.bucket.wanUp > 0 ? DS.Colors.upload : .secondary)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
                .width(min: 70, ideal: 88, max: 145)

                TableColumn("公网 ↓", value: \.bucket.wanDown) { r in
                    Text(verbatim: Fmt.bytes(r.bucket.wanDown))
                        .font(DS.Typography.monoSmall)
                        .monospacedDigit()
                        .foregroundStyle(r.bucket.wanDown > 0 ? DS.Colors.download : .secondary)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
                .width(min: 70, ideal: 88, max: 145)

                TableColumn("空闲时 ↑", value: \.bucket.idleWanUp) { r in
                    Text(verbatim: Fmt.bytes(r.bucket.idleWanUp))
                        .font(DS.Typography.monoSmall)
                        .monospacedDigit()
                        .foregroundStyle(r.bucket.idleWanUp > 0 ? DS.Colors.statusNotice : .secondary)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
                .width(min: 68, ideal: 84, max: 135)

                TableColumn("局域网 ↑↓") { r in
                    Text(verbatim: Fmt.bytes(r.bucket.lanUp &+ r.bucket.lanDown))
                        .font(DS.Typography.monoSmall)
                        .monospacedDigit()
                        .foregroundStyle((r.bucket.lanUp &+ r.bucket.lanDown) > 0 ? DS.Colors.lan : .secondary)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
                .width(min: 72, ideal: 90, max: 145)

                TableColumn("未归类 ↑", value: \.bucket.unclassifiedUp) { r in
                    Text(verbatim: Fmt.bytes(r.bucket.unclassifiedUp))
                        .font(DS.Typography.monoSmall)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
                .width(min: 68, ideal: 84, max: 135)

                TableColumn("网卡总上传", value: \.bucket.totalUp) { r in
                    Text(verbatim: Fmt.bytes(r.bucket.totalUp))
                        .font(DS.Typography.monoSmall)
                        .monospacedDigit()
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
                .width(min: 76, ideal: 94, max: 155)
            }
            .frame(height: 240)
            .clipShape(RoundedRectangle(cornerRadius: DS.Radius.card, style: .continuous))
        }
    }

    private func reloadHistory(flushFirst: Bool) {
        let curGranularity = granularity
        let curOffset = pageOffset
        let loc = appState.locationFilter

        let runQuery: @MainActor @Sendable () -> Void = {
            let cal = Calendar.current
            let now = Date()

            appState.db.query4WeekHeatmapAsync(now: now, locationFilter: loc) { cells in
                heatmapCells = cells
            }

            switch curGranularity {
            case .daily:
                let pageDays = 14
                let endDay = cal.date(byAdding: .day, value: -(curOffset * pageDays), to: cal.startOfDay(for: now)) ?? now
                let startDay = cal.date(byAdding: .day, value: -(pageDays - 1), to: endDay) ?? endDay
                let startTs = TimeBucket.startOfDay(startDay)
                let endTs = TimeBucket.endOfDay(endDay)

                appState.db.queryHourlyTotalsAsync(from: startTs, to: endTs, locationFilter: loc) { hourlyMap in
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

                appState.db.queryHourlyTotalsAsync(
                    from: Int(startMonth.timeIntervalSince1970),
                    to: Int(afterEndMonth.timeIntervalSince1970),
                    locationFilter: loc
                ) { hourlyMap in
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
}
