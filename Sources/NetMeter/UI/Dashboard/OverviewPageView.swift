import Charts
import SwiftUI

/// B3 概览页重排（信息层级：A1 今日结论 Hero → 4 张关键数字卡片 → 全宽实时趋势 → 24h 分布 + 上传构成与分类条形图）
struct OverviewPageView: View {
    @ObservedObject var appState: AppState
    @Environment(\.colorScheme) private var colorScheme

    @State private var realtimeMinutes: Int = 5
    @State private var realtimeScope: RateScopeMode = .wanOnly
    @State private var hoveredHour: HourlyTrafficPoint?
    @State private var hoveredRatePoint: RatePoint?
    @State private var showAllInsightRules: Bool = false

    init(
        appState: AppState,
        initialHoveredRatePoint: RatePoint? = nil,
        initialHoveredHour: HourlyTrafficPoint? = nil
    ) {
        self.appState = appState
        _hoveredRatePoint = State(initialValue: initialHoveredRatePoint)
        _hoveredHour = State(initialValue: initialHoveredHour)
    }

    private var filteredRealtimePoints: [RatePoint] {
        let cutoff = Date().addingTimeInterval(TimeInterval(-realtimeMinutes * 60))
        let raw = appState.rateHistory.filter { $0.date >= cutoff }
        let pts = raw.isEmpty ? appState.rateHistory : raw
        guard pts.count > 60 else { return pts }
        let step = max(2, pts.count / 55)
        var sampled: [RatePoint] = []
        sampled.reserveCapacity(60)
        for idx in stride(from: 0, to: pts.count - 1, by: step) {
            sampled.append(pts[idx])
        }
        if let last = pts.last, sampled.last?.id != last.id {
            sampled.append(last)
        }
        return sampled
    }

    private struct DonutSlice: Identifiable {
        let id: String
        let category: String
        let bytes: UInt64
        let color: Color
    }

    private var uploadSlices: [DonutSlice] {
        let t = appState.todayBucket
        return [
            DonutSlice(id: "wan", category: "公网上传", bytes: t.wanUp, color: DS.Colors.upload),
            DonutSlice(id: "lan", category: "局域网上传", bytes: t.lanUp, color: DS.Colors.lan),
            DonutSlice(id: "unc", category: "未归类开销", bytes: t.unclassifiedUp, color: DS.Colors.unclassified.opacity(0.55)),
        ]
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DS.Space.md) {
                if !appState.nettopAvailable {
                    degradedWarningBanner
                }

                // 1. 顶部 Hero 区：左 A1 洞察结论卡片 + 右 今日公网上传大数字与 7 日均值对比迷你柱
                heroSection

                // 2. 关键数字：一行 4 张卡片（今日公网↑、今日公网↓、本周期公网↑ 含配额进度环、无人值守上传）
                kpiCardsRow

                // 3. 全宽实时速率趋势图（十字准线 + 浮动 tooltip）
                realtimeChartCard

                // 4. 底部两栏：左 今日 24h 分布 + 右 上传构成（环形图 + 三口径合并说明 + 按应用分类条形图）
                bottomChartsRow
            }
            .padding(DS.Space.md)
        }
    }

    private var degradedWarningBanner: some View {
        HStack(spacing: DS.Space.xs) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(DS.Colors.statusNotice)
            Text("无法获取应用级数据（nettop 不可用），当前仅统计物理网卡总流量。")
                .font(DS.Typography.secondaryMedium)
            Spacer()
        }
        .padding(DS.Space.sm)
        .background(DS.Colors.statusNotice.opacity(0.12), in: RoundedRectangle(cornerRadius: DS.Radius.card, style: .continuous))
    }

    // MARK: - 1. 顶部 Hero 区（A1 结论卡片 + 7 日均值对比卡片）

    private var heroSection: some View {
        HStack(alignment: .top, spacing: DS.Space.md) {
            insightHeroCard
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            todayVs7DayAvgCard
                .frame(width: 276)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var insightHeroCard: some View {
        let insight = appState.dailyInsight
        let displayedItems = showAllInsightRules ? insight.items : Array(insight.items.prefix(3))

        return DSCard(padding: DS.Space.md, hoverable: true) {
            VStack(alignment: .leading, spacing: DS.Space.sm) {
                HStack(spacing: DS.Space.xs) {
                    DSStatusBadge(level: insight.level)
                    Text("今日上行诊断结论")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary)

                    if let ongoing = appState.ongoingEvent {
                        Button {
                            appState.selectedDashboardSection = .events
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "bolt.fill")
                                    .font(.system(size: 9.5))
                                Text(verbatim: "突发上传进行中 (\(Fmt.bytes(ongoing.totalWanUp)))")
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .monospacedDigit()
                                    .lineLimit(1)
                            }
                            .foregroundStyle(DS.Colors.statusAnomaly)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(DS.Colors.statusAnomaly.opacity(0.14), in: Capsule())
                            .fixedSize()
                        }
                        .buttonStyle(.plain)
                    }

                    Spacer()

                    if insight.items.count > 3 {
                        Button(showAllInsightRules ? "收起细项" : "展开全部 \(insight.items.count) 项") {
                            withAnimation(.easeOut(duration: 0.2)) {
                                showAllInsightRules.toggle()
                            }
                        }
                        .buttonStyle(.plain)
                        .font(DS.Typography.secondaryMedium)
                        .foregroundStyle(DS.Colors.download)
                        .lineLimit(1)
                        .fixedSize()
                    }
                }
                .frame(height: 22)

                Text(verbatim: insight.headline)
                    .font(.system(size: 14.5, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineSpacing(3)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, minHeight: 40, maxHeight: 40, alignment: .topLeading)

                if !displayedItems.isEmpty {
                    Divider().opacity(0.6)
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(displayedItems) { item in
                            HStack(alignment: .firstTextBaseline, spacing: DS.Space.xs) {
                                DSStatusDot(level: item.level, size: 6.5)
                                Text(verbatim: item.title)
                                    .font(DS.Typography.secondaryMedium)
                                    .foregroundStyle(.primary.opacity(0.88))
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                                Text(verbatim: "— \(item.detail)")
                                    .font(DS.Typography.secondary)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(showAllInsightRules ? 3 : 1)
                                Spacer(minLength: 0)
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    private var todayVs7DayAvgCard: some View {
        let todayUp = appState.todayBucket.wanUp
        let avg7 = appState.dailyInsight.avg7DayWanUp
        let maxBar = Double(max(1, max(todayUp, avg7)))
        let yesterdayDelta = Fmt.deltaPercentText(today: todayUp, yesterday: appState.yesterdaySamePeriodBucket.wanUp)

        return DSCard(padding: DS.Space.md, hoverable: true) {
            VStack(alignment: .leading, spacing: DS.Space.sm) {
                HStack {
                    Text("今日公网上传")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer()
                    Text(verbatim: yesterdayDelta.text)
                        .font(.system(size: 10.5, weight: .medium, design: .rounded))
                        .monospacedDigit()
                        .lineLimit(1)
                        .foregroundStyle(
                            yesterdayDelta.isUp == nil
                                ? Color.secondary
                                : (yesterdayDelta.isUp == true ? DS.Colors.upload : DS.Colors.statusNormal)
                        )
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(DS.Colors.subtleFill(colorScheme), in: Capsule())
                        .fixedSize()
                }
                .frame(height: 20)

                DSMetricBytesText(bytes: todayUp, size: 28, color: DS.Colors.upload, prefix: "↑")

                Spacer(minLength: 2)

                // 与 7 日均值对比双行迷你柱
                VStack(alignment: .leading, spacing: 6) {
                    miniComparisonBarRow(
                        label: "今日累计",
                        valueText: Fmt.bytes(todayUp),
                        ratio: Double(todayUp) / maxBar,
                        fill: AnyShapeStyle(DS.Colors.uploadGradient)
                    )
                    miniComparisonBarRow(
                        label: "近7日日均",
                        valueText: avg7 > 0 ? Fmt.bytes(avg7) : "基线积累中",
                        ratio: avg7 > 0 ? (Double(avg7) / maxBar) : 0.08,
                        fill: AnyShapeStyle(Color.secondary.opacity(0.32))
                    )
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    private func miniComparisonBarRow(label: String, valueText: String, ratio: Double, fill: AnyShapeStyle) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(verbatim: label)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                Text(verbatim: valueText)
                    .font(DS.Typography.monoCaption)
                    .monospacedDigit()
                    .lineLimit(1)
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 72, alignment: .trailing)
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.07))
                    Capsule()
                        .fill(fill)
                        .frame(width: max(6, geo.size.width * min(1.0, max(0, ratio))))
                }
            }
            .frame(height: 5.5)
        }
    }

    // MARK: - 2. 关键数字一行 4 张卡片（B3.2）

    private var kpiCardsRow: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: DS.Space.sm), count: 4), spacing: DS.Space.sm) {
            kpiSparklineCard(
                title: "今日公网 ↑",
                bytes: appState.todayBucket.wanUp,
                subtitle: yesterdaySubtitle(today: appState.todayBucket.wanUp, yesterday: appState.yesterdaySamePeriodBucket.wanUp),
                accent: DS.Colors.upload,
                gradient: DS.Colors.uploadAreaGradient,
                series: appState.todayHourlyPoints.map { Double($0.bucket.wanUp) }
            )

            kpiSparklineCard(
                title: "今日公网 ↓",
                bytes: appState.todayBucket.wanDown,
                subtitle: yesterdaySubtitle(today: appState.todayBucket.wanDown, yesterday: appState.yesterdaySamePeriodBucket.wanDown),
                accent: DS.Colors.download,
                gradient: DS.Colors.downloadAreaGradient,
                series: appState.todayHourlyPoints.map { Double($0.bucket.wanDown) }
            )

            cycleUploadKpiCard

            idleUploadKpiCard
        }
    }

    private var cycleUploadKpiCard: some View {
        let cycUp = appState.billingCycleBucket.wanUp
        let quotaGB = appState.settings.monthlyWanUploadQuotaGB ?? 0
        let quotaBytes = quotaGB * 1_000_000_000.0
        let cycRange = TimeBucket.billingCycleRange(startDay: appState.settings.billingStartDay)

        return DSCard(padding: DS.Space.md, hoverable: true) {
            VStack(alignment: .leading, spacing: DS.Space.xs) {
                HStack {
                    Text("本周期公网 ↑")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer()
                    Text(verbatim: "\(Fmt.shortDateFormatter.string(from: cycRange.start))起")
                        .font(.system(size: 10))
                        .monospacedDigit()
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
                .frame(height: 20)

                HStack(alignment: .center, spacing: DS.Space.xs) {
                    VStack(alignment: .leading, spacing: 6) {
                        DSMetricBytesText(bytes: cycUp, size: 22, color: DS.Colors.upload)
                        if quotaBytes > 0 {
                            Text(String(format: "月度配额 %.0f GB", quotaGB))
                                .font(DS.Typography.secondary)
                                .foregroundStyle(.secondary)
                        } else {
                            miniSparkline(
                                series: appState.monthDailyPoints.map { Double($0.bucket.wanUp) },
                                accent: DS.Colors.upload,
                                gradient: DS.Colors.uploadAreaGradient
                            )
                            .frame(height: 24)
                        }
                    }
                    Spacer(minLength: 0)
                    if quotaBytes > 0 {
                        let ratio = Double(cycUp) / quotaBytes
                        DSProgressRing(
                            progress: ratio,
                            size: 40,
                            lineWidth: 4.5,
                            tint: ratio >= 1.0 ? DS.Colors.statusAnomaly : (ratio >= 0.8 ? DS.Colors.statusNotice : DS.Colors.upload)
                        )
                    }
                }

                Text(verbatim: "周期公网 ↓ \(Fmt.bytes(appState.billingCycleBucket.wanDown))")
                    .font(DS.Typography.secondary)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    private var idleUploadKpiCard: some View {
        let idleUp = appState.todayBucket.idleWanUp
        let totalWanUp = max(1, appState.todayBucket.wanUp)
        let pct = appState.todayBucket.wanUp > 0 ? min(100, Int(round(Double(idleUp) / Double(totalWanUp) * 100))) : 0
        let tint = idleUp >= 200_000_000 ? DS.Colors.statusNotice : (idleUp > 0 ? DS.Colors.upload : DS.Colors.statusNormal)

        return DSCard(padding: DS.Space.md, hoverable: true) {
            VStack(alignment: .leading, spacing: DS.Space.xs) {
                HStack {
                    Text("无人值守上传")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer()
                    if appState.isUserIdle {
                        DSStatusBadge(level: .notice, customText: "空闲中")
                    } else {
                        Image(systemName: "moon.zzz")
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                    }
                }
                .frame(height: 20)

                DSMetricBytesText(bytes: idleUp, size: 22, color: tint)

                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.primary.opacity(0.07))
                        Capsule()
                            .fill(tint)
                            .frame(width: max(4, geo.size.width * min(1.0, Double(idleUp) / Double(totalWanUp))))
                    }
                }
                .frame(height: 5)
                .padding(.vertical, 9.5)

                Text(verbatim: idleUp > 0 ? "占今日上传 \(pct)% · 空闲期" : "离开电脑期间无异常上传")
                    .font(DS.Typography.secondary)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    private func kpiSparklineCard(
        title: String,
        bytes: UInt64,
        subtitle: String,
        accent: Color,
        gradient: LinearGradient,
        series: [Double]
    ) -> some View {
        DSCard(padding: DS.Space.md, hoverable: true) {
            VStack(alignment: .leading, spacing: DS.Space.xs) {
                Text(verbatim: title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .frame(height: 20, alignment: .leading)

                DSMetricBytesText(bytes: bytes, size: 22, color: accent)

                miniSparkline(series: series, accent: accent, gradient: gradient)
                    .frame(height: 24)

                Text(verbatim: subtitle)
                    .font(DS.Typography.secondary)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    private func miniSparkline(series: [Double], accent: Color, gradient: LinearGradient) -> some View {
        Chart {
            ForEach(Array(series.enumerated()), id: \.offset) { idx, val in
                AreaMark(x: .value("i", idx), y: .value("v", max(0, val)))
                    .interpolationMethod(.monotone)
                    .foregroundStyle(gradient)
                LineMark(x: .value("i", idx), y: .value("v", max(0, val)))
                    .interpolationMethod(.monotone)
                    .lineStyle(StrokeStyle(lineWidth: 1.5))
                    .foregroundStyle(accent)
            }
        }
        .chartYScale(domain: .automatic(includesZero: true))
        .chartXAxis(.hidden)
        .chartYAxis(.hidden)
        .chartLegend(.hidden)
    }

    private func yesterdaySubtitle(today: UInt64, yesterday: UInt64) -> String {
        if yesterday == 0 { return "昨日无数据" }
        let d = Fmt.deltaPercentText(today: today, yesterday: yesterday)
        return "较昨日同时段 \(d.text)"
    }

    // MARK: - 3. 全宽实时速率趋势图（十字准线 + 绘图区边界钳制浮动 Tooltip，头部恒定高度零抖动）

    private var realtimeChartCard: some View {
        let curUp = realtimeScope == .wanOnly ? appState.wanUpRate : appState.totalUpRate
        let curDown = realtimeScope == .wanOnly ? appState.wanDownRate : appState.totalDownRate
        let isMirrored = appState.settings.chartStyle == .centeredBars

        return DSCard(padding: DS.Space.md) {
            VStack(alignment: .leading, spacing: DS.Space.sm) {
                HStack(alignment: .center, spacing: DS.Space.xs) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("实时速率趋势")
                            .font(DS.Typography.sectionTitle)
                            .lineLimit(1)
                        HStack(spacing: DS.Space.xs) {
                            HStack(spacing: 4) {
                                Circle().fill(DS.Colors.upload).frame(width: 7, height: 7)
                                Text(verbatim: "上传 \(Fmt.rate(curUp)) (\(Fmt.mbps(curUp)))")
                                    .font(DS.Typography.monoSmall)
                                    .monospacedDigit()
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.74)
                                    .foregroundStyle(DS.Colors.upload)
                                    .frame(width: 138, alignment: .leading)
                            }
                            HStack(spacing: 4) {
                                Circle().fill(DS.Colors.download).frame(width: 7, height: 7)
                                Text(verbatim: "下载 \(Fmt.rate(curDown)) (\(Fmt.mbps(curDown)))")
                                    .font(DS.Typography.monoSmall)
                                    .monospacedDigit()
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.74)
                                    .foregroundStyle(DS.Colors.download)
                                    .frame(width: 138, alignment: .leading)
                            }
                        }
                    }

                    Spacer(minLength: DS.Space.xxs)

                    Picker("", selection: $appState.settings.chartStyle) {
                        Text("镜像频谱").tag(PopoverChartStyle.centeredBars)
                        Text("面积曲线").tag(PopoverChartStyle.smoothArea)
                    }
                    .pickerStyle(.segmented)
                    .controlSize(.small)
                    .labelsHidden()
                    .fixedSize()

                    Picker("", selection: $realtimeScope) {
                        Text("仅公网").tag(RateScopeMode.wanOnly)
                        Text("网卡总计").tag(RateScopeMode.totalInterface)
                    }
                    .pickerStyle(.segmented)
                    .controlSize(.small)
                    .labelsHidden()
                    .fixedSize()

                    Picker("", selection: $realtimeMinutes) {
                        Text("1 分钟").tag(1)
                        Text("5 分钟").tag(5)
                        Text("10 分钟").tag(10)
                    }
                    .pickerStyle(.segmented)
                    .controlSize(.small)
                    .labelsHidden()
                    .fixedSize()
                }
                .frame(height: 38)

                if isMirrored {
                    DSCenteredMirroredRateChart(
                        points: filteredRealtimePoints,
                        windowSeconds: TimeInterval(realtimeMinutes * 60),
                        scope: realtimeScope,
                        axisSide: .leading,
                        showBottomTimeAxis: true,
                        externalHoveredPoint: hoveredRatePoint
                    )
                    .frame(height: 152)
                } else {
                    Chart {
                        ForEach(filteredRealtimePoints) { pt in
                            let dRate = max(0, realtimeScope == .wanOnly ? pt.wanDownRate : pt.totalDownRate)
                            let uRate = max(0, realtimeScope == .wanOnly ? pt.wanUpRate : pt.totalUpRate)

                            AreaMark(
                                x: .value("时间", pt.date),
                                y: .value("速率", dRate),
                                series: .value("类型", "下载")
                            )
                            .interpolationMethod(.monotone)
                            .foregroundStyle(DS.Colors.downloadAreaGradient)

                            LineMark(
                                x: .value("时间", pt.date),
                                y: .value("速率", dRate),
                                series: .value("类型", "下载")
                            )
                            .interpolationMethod(.monotone)
                            .lineStyle(StrokeStyle(lineWidth: 1.8))
                            .foregroundStyle(DS.Colors.download)

                            AreaMark(
                                x: .value("时间", pt.date),
                                y: .value("速率", uRate),
                                series: .value("类型", "上传")
                            )
                            .interpolationMethod(.monotone)
                            .foregroundStyle(DS.Colors.uploadAreaGradient)

                            LineMark(
                                x: .value("时间", pt.date),
                                y: .value("速率", uRate),
                                series: .value("类型", "上传")
                            )
                            .interpolationMethod(.monotone)
                            .lineStyle(StrokeStyle(lineWidth: 1.8))
                            .foregroundStyle(DS.Colors.upload)
                        }

                        if let hp = hoveredRatePoint {
                            RuleMark(x: .value("悬停", hp.date))
                                .foregroundStyle(Color.secondary.opacity(0.45))
                                .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 3]))
                        }
                    }
                    .chartYScale(domain: .automatic(includesZero: true))
                    .chartXAxis {
                        AxisMarks(values: .automatic(desiredCount: 5)) { value in
                            AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5))
                                .foregroundStyle(DS.Colors.chartGrid)
                            AxisValueLabel {
                                if let d = value.as(Date.self) {
                                    Text(verbatim: Fmt.timeHMSFormatter.string(from: d))
                                        .font(DS.Typography.monoCaption)
                                        .monospacedDigit()
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                    .chartYAxis {
                        AxisMarks(position: .leading, values: .automatic(desiredCount: 4)) { value in
                            AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5, dash: [3, 3]))
                                .foregroundStyle(DS.Colors.chartGrid)
                            AxisValueLabel {
                                if let v = value.as(Double.self) {
                                    Text(verbatim: Fmt.menuRate(max(0, v)))
                                        .font(DS.Typography.monoCaption)
                                        .monospacedDigit()
                                        .foregroundStyle(.secondary)
                                        .frame(width: 58, alignment: .trailing)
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
                                                    hoveredRatePoint = filteredRealtimePoints.min(by: {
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
                                    let hUp = realtimeScope == .wanOnly ? hp.wanUpRate : hp.totalUpRate
                                    let hDown = realtimeScope == .wanOnly ? hp.wanDownRate : hp.totalDownRate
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
                    .frame(height: 152)
                }
            }
        }
    }

    // MARK: - 4. 底部两栏：左 今日 24h 分布 + 右 上传构成（环形图 + 按分类条形图 + 口径说明）

    private var bottomChartsRow: some View {
        HStack(alignment: .top, spacing: DS.Space.md) {
            hourlyBarCard
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            uploadCompositionCard
                .frame(width: 356)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var hourlyBarCard: some View {
        let hasAnyTraffic = appState.todayHourlyPoints.contains { $0.bucket.wanUp > 0 || $0.bucket.wanDown > 0 }

        return DSCard(padding: DS.Space.md) {
            VStack(alignment: .leading, spacing: DS.Space.sm) {
                HStack {
                    Text("今日 24h 分布")
                        .font(DS.Typography.sectionTitle)
                        .lineLimit(1)
                    Spacer()
                    HStack(spacing: DS.Space.sm) {
                        legendDot(title: "公网上传", color: DS.Colors.upload)
                        legendDot(title: "公网下载", color: DS.Colors.download)
                    }
                    .fixedSize()
                }
                .frame(height: 22)

                if !hasAnyTraffic {
                    DSEmptyStateView(
                        symbol: "chart.bar.xaxis",
                        title: "今日暂无公网分时记录",
                        message: "产生公网连接传输后，此处将按小时展示全天上/下行流量柱状分布。"
                    )
                } else {
                    Chart {
                        ForEach(appState.todayHourlyPoints) { pt in
                            let hIndex = Int(pt.hourLabel.prefix(2)) ?? 0
                            BarMark(
                                x: .value("小时", hIndex),
                                y: .value("字节", Double(pt.bucket.wanUp))
                            )
                            .foregroundStyle(DS.Colors.uploadGradient)
                            .position(by: .value("方向", "公网上传"))
                            .cornerRadius(3)

                            BarMark(
                                x: .value("小时", hIndex),
                                y: .value("字节", Double(pt.bucket.wanDown))
                            )
                            .foregroundStyle(DS.Colors.downloadGradient)
                            .position(by: .value("方向", "公网下载"))
                            .cornerRadius(3)
                        }

                        if let h = hoveredHour, let hIdx = Int(h.hourLabel.prefix(2)) {
                            RuleMark(x: .value("悬停", hIdx))
                                .foregroundStyle(Color.secondary.opacity(0.4))
                                .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
                        }
                    }
                    .chartXScale(domain: -0.5...23.5)
                    .chartXAxis {
                        AxisMarks(values: [0, 4, 8, 12, 16, 20]) { value in
                            AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5))
                                .foregroundStyle(DS.Colors.chartGrid)
                            AxisValueLabel {
                                if let h = value.as(Int.self) {
                                    Text(String(format: "%02d时", h))
                                        .font(DS.Typography.monoCaption)
                                        .foregroundStyle(.secondary)
                                }
                            }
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
                                        .foregroundStyle(.secondary)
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
                                                   let hVal: Double = proxy.value(atX: min(max(0, x), plotRect.width)) {
                                                    let idx = min(23, max(0, Int(round(hVal))))
                                                    if idx < appState.todayHourlyPoints.count {
                                                        hoveredHour = appState.todayHourlyPoints[idx]
                                                    }
                                                } else {
                                                    hoveredHour = nil
                                                }
                                            }
                                        case .ended:
                                            hoveredHour = nil
                                        }
                                    }

                                if let h = hoveredHour, let plotFrame = proxy.plotFrame {
                                    let plotRect = geo[plotFrame]
                                    let hIdx = Int(h.hourLabel.prefix(2)) ?? 0
                                    let anchorX = proxy.position(forX: hIdx) ?? (plotRect.width / 2)
                                    DSPlotFloatingTooltip(
                                        plotRect: plotRect,
                                        anchorX: anchorX,
                                        chipWidth: DSChartTooltipChip.Style.regular.totalWidth,
                                        chipHeight: DSChartTooltipChip.Style.regular.height
                                    ) {
                                        DSChartTooltipChip(
                                            title: h.hourLabel,
                                            uploadText: Fmt.bytes(h.bucket.wanUp),
                                            downloadText: Fmt.bytes(h.bucket.wanDown),
                                            style: .regular
                                        )
                                    }
                                }
                            }
                        }
                    }
                    .frame(maxHeight: .infinity)
                    .frame(minHeight: 215)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    private var uploadCompositionCard: some View {
        let t = appState.todayBucket
        let sliceSum = uploadSlices.reduce(UInt64(0)) { $0 &+ $1.bytes }
        let denom = max(t.totalUp, sliceSum)
        let nonZeroSlices = uploadSlices.filter { $0.bytes > 0 }
        let cats = Array(appState.todayCategoryBreakdown.prefix(4))
        let maxCat = max(1, cats.first?.wanUp ?? 1)

        return DSCard(padding: DS.Space.md) {
            VStack(alignment: .leading, spacing: DS.Space.sm) {
                HStack {
                    Text("上传构成与口径核对")
                        .font(DS.Typography.sectionTitle)
                        .lineLimit(1)
                    Spacer()
                    Text(verbatim: "物理网卡 ↑ \(Fmt.bytes(denom))")
                        .font(DS.Typography.monoCaption)
                        .monospacedDigit()
                        .lineLimit(1)
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 108, alignment: .trailing)
                }
                .frame(height: 22)

                // 上半部：公网 / 局域网 / 未归类 环形图 + 三口径明细（吸收原拥挤的三口径条）
                HStack(spacing: DS.Space.sm) {
                    ZStack {
                        if nonZeroSlices.isEmpty {
                            Chart {
                                SectorMark(angle: .value("空", 1.0), innerRadius: .ratio(0.64))
                                    .foregroundStyle(Color.primary.opacity(0.08))
                            }
                        } else {
                            Chart(nonZeroSlices) { s in
                                SectorMark(
                                    angle: .value("字节", Double(s.bytes)),
                                    innerRadius: .ratio(0.64),
                                    angularInset: 1.5
                                )
                                .cornerRadius(3.5)
                                .foregroundStyle(s.color)
                            }
                        }
                        VStack(spacing: 1) {
                            Text("公网占比")
                                .font(.system(size: 9))
                                .foregroundStyle(.secondary)
                            let wanPct = denom > 0 ? (Double(t.wanUp) / Double(denom) * 100.0) : 0
                            Text(String(format: "%.0f%%", wanPct))
                                .font(.system(size: 13, weight: .bold, design: .rounded))
                                .monospacedDigit()
                                .foregroundStyle(DS.Colors.upload)
                        }
                    }
                    .frame(width: 88, height: 88)

                    VStack(spacing: 5) {
                        ForEach(uploadSlices) { s in
                            let pct = denom > 0 ? (Double(s.bytes) / Double(denom) * 100.0) : 0
                            HStack(spacing: 5) {
                                Circle().fill(s.color).frame(width: 7, height: 7)
                                Text(verbatim: s.category)
                                    .font(DS.Typography.secondary)
                                    .lineLimit(1)
                                Spacer(minLength: 2)
                                Text(verbatim: Fmt.bytes(s.bytes))
                                    .font(DS.Typography.monoCaption)
                                    .monospacedDigit()
                                    .lineLimit(1)
                                    .fontWeight(.medium)
                                    .frame(width: 64, alignment: .trailing)
                                Text(String(format: "%3.0f%%", pct))
                                    .font(DS.Typography.monoCaption)
                                    .monospacedDigit()
                                    .lineLimit(1)
                                    .foregroundStyle(.secondary)
                                    .frame(width: 30, alignment: .trailing)
                            }
                        }
                    }
                }

                Text("注：局域网传输（如 SMB）不经过外网；未归类含 App 未运行期间补算的网卡计数、内网大文件下载回传的纯 TCP ACK 确认帧及帧头开销。")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Divider().opacity(0.65)

                // 下半部：A5 公网上传按分类条形图
                HStack {
                    Text("公网上传按分类")
                        .font(.system(size: 12, weight: .semibold))
                    Spacer()
                    Button("全部应用 ›") {
                        appState.selectedDashboardSection = .apps
                    }
                    .buttonStyle(.plain)
                    .font(DS.Typography.secondaryMedium)
                    .foregroundStyle(DS.Colors.download)
                }

                if cats.isEmpty {
                    Text("今日暂无公网应用分类数据")
                        .font(DS.Typography.secondary)
                        .foregroundStyle(.tertiary)
                        .padding(.vertical, DS.Space.xs)
                } else {
                    VStack(spacing: 6) {
                        ForEach(cats, id: \.category) { item in
                            VStack(alignment: .leading, spacing: 2.5) {
                                HStack(spacing: 5) {
                                    Image(systemName: item.category.symbol)
                                        .font(.system(size: 10))
                                        .foregroundStyle(item.category.tint)
                                        .frame(width: 13)
                                    Text(verbatim: item.category.rawValue)
                                        .font(DS.Typography.secondaryMedium)
                                        .lineLimit(1)
                                    Spacer()
                                    Text(verbatim: Fmt.bytes(item.wanUp))
                                        .font(DS.Typography.monoCaption)
                                        .monospacedDigit()
                                        .lineLimit(1)
                                        .foregroundStyle(.primary.opacity(0.88))
                                        .frame(width: 64, alignment: .trailing)
                                }
                                GeometryReader { geo in
                                    ZStack(alignment: .leading) {
                                        Capsule().fill(Color.primary.opacity(0.07))
                                        Capsule()
                                            .fill(item.category.tint)
                                            .frame(width: max(5, geo.size.width * (Double(item.wanUp) / Double(maxCat))))
                                    }
                                }
                                .frame(height: 5)
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    private func legendDot(title: String, color: Color) -> some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(verbatim: title)
                .font(DS.Typography.secondary)
                .foregroundStyle(.secondary)
        }
    }
}
