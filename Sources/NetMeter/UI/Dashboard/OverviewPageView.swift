import Charts
import SwiftUI

/// B3 概览页重排（信息层级：A1 今日结论 Hero → 4 张关键数字卡片 → 全宽实时趋势 → 24h 分布 + 上传构成与分类条形图）
struct OverviewPageView: View {
    @ObservedObject var appState: AppState
    @Environment(\.colorScheme) private var colorScheme

    @State private var realtimeMinutes: Int = 5
    @State private var hoveredHour: HourlyTrafficPoint?
    private let initialHoveredRatePoint: RatePoint?
    @State private var showAllInsightRules: Bool = false
    @State private var drilldownSnapshot: Database.TimeMachineDrilldownSnapshot? = nil
    @State private var isLoadingDrilldown: Bool = false
    @State private var selectedHourTs: Int? = nil
    @State private var copiedDiagSnapshot: Bool = false

    init(
        appState: AppState,
        initialHoveredRatePoint: RatePoint? = nil,
        initialHoveredHour: HourlyTrafficPoint? = nil
    ) {
        self.appState = appState
        self.initialHoveredRatePoint = initialHoveredRatePoint
        _hoveredHour = State(initialValue: initialHoveredHour)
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
            DonutSlice(id: "unc", category: "系统与未归类", bytes: t.unclassifiedUp, color: DS.Colors.unclassified.opacity(0.55)),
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

                // 4. 底部两栏：左 今日 24h 分布（支持点击时光机下钻） + 右 上传构成
                bottomChartsRow

                // 5. 流量时光机下钻面板（点击 24h 柱状图某整点后展开）
                if let snap = drilldownSnapshot {
                    TimeMachineDrilldownCard(
                        appState: appState,
                        snapshot: snap,
                        isLoading: isLoadingDrilldown,
                        onClose: {
                            withAnimation(.easeOut(duration: 0.16)) {
                                drilldownSnapshot = nil
                                selectedHourTs = nil
                            }
                        }
                    )
                }

                // 6. 原生宽带测速 & Bufferbloat 负载响应度体检 + 一键排障快照
                speedTestAndDiagnosticsCard
            }
            .padding(DS.Space.md)
        }
    }

    private var degradedWarningBanner: some View {
        HStack(spacing: DS.Space.xs) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(DS.Colors.statusNotice)
            Text("暂无法获取应用级流量明细，当前仅统计网络接口总流量。")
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
                .frame(width: appState.dashboardWindowWidth < 1060 ? 252 : 276)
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
                    Text("今日流量洞察")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary)

                    if let ongoing = appState.ongoingEvent {
                        Button {
                            appState.selectedDashboardSection = .events
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "bolt.fill")
                                    .font(.system(size: 9.5))
                                Text(verbatim: "高上传进行中 · \(Fmt.bytes(ongoing.totalWanUp))")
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
                        Button(showAllInsightRules ? "收起" : "查看全部 \(insight.items.count) 项") {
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
                    Divider().opacity(0.55)
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(displayedItems) { item in
                            HStack(alignment: .firstTextBaseline, spacing: DS.Space.xs) {
                                DSStatusDot(level: item.level, size: 6)
                                Text(verbatim: item.title)
                                    .font(DS.Typography.secondaryMedium)
                                    .foregroundStyle(.primary.opacity(0.9))
                                    .lineLimit(1)
                                    .layoutPriority(1)
                                Text(verbatim: "· \(item.detail)")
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
                        label: "近 7 日日均",
                        valueText: avg7 > 0 ? Fmt.bytes(avg7) : "统计中",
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
                title: "今日公网 ↓",
                hintText: "访问外部互联网产生的真实下载流量（已排除家庭内网 NAS / 隔空投送传输）。",
                hintId: "ov_hint_wan_down",
                bytes: appState.todayBucket.wanDown,
                subtitle: yesterdaySubtitle(today: appState.todayBucket.wanDown, yesterday: appState.yesterdaySamePeriodBucket.wanDown),
                accent: DS.Colors.download,
                gradient: DS.Colors.downloadAreaGradient,
                series: appState.todayHourlyPoints.map { Double($0.bucket.wanDown) }
            )

            cycleUploadKpiCard

            idleUploadKpiCard

            kpiSparklineCard(
                title: "局域网传输 ↑↓",
                hintText: "内网设备间（NAS、屏幕共享、AirDrop）流量免计宽带；「未归类」为停机补算差额与底层协议包头开销。",
                hintId: "ov_hint_lan",
                bytes: appState.todayBucket.lanUp &+ appState.todayBucket.lanDown,
                subtitle: "内网免计费 · 未归类 ↑ \(Fmt.bytes(appState.todayBucket.unclassifiedUp))",
                accent: DS.Colors.lan,
                gradient: LinearGradient(
                    colors: [DS.Colors.lan.opacity(0.28), DS.Colors.lan.opacity(0.02)],
                    startPoint: .top,
                    endPoint: .bottom
                ),
                series: appState.todayHourlyPoints.map { Double($0.bucket.lanUp &+ $0.bucket.lanDown) }
            )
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

                Text(verbatim: "本周期下载 \(Fmt.bytes(appState.billingCycleBucket.wanDown))")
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
                HStack(spacing: 4) {
                    Text("空闲时段上传")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    DSInfoHint(
                        text: "当键鼠无操作超过空闲阈值或 Mac 锁屏后产生的公网上传；偏高通常意味着云盘同步、P2P 保种或异常后台回传。",
                        id: "ov_hint_idle_up"
                    )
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

                Text(verbatim: idleUp > 0 ? "占今日公网上传 \(pct)%" : "空闲时段无异常上传")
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
        hintText: String? = nil,
        hintId: String = "",
        bytes: UInt64,
        subtitle: String,
        accent: Color,
        gradient: LinearGradient,
        series: [Double]
    ) -> some View {
        DSCard(padding: DS.Space.md, hoverable: true) {
            VStack(alignment: .leading, spacing: DS.Space.xs) {
                HStack(spacing: 4) {
                    Text(verbatim: title)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    if let hintText, !hintId.isEmpty {
                        DSInfoHint(text: hintText, id: hintId)
                    }
                    Spacer(minLength: 0)
                }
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
        Canvas { ctx, size in
            let w = size.width
            let h = size.height
            guard w > 4, h > 4 else { return }
            let vals = series.map { max(0, $0) }
            let peak = max(1.0, vals.max() ?? 1.0)
            let hasSignal = (vals.max() ?? 0) > 0
            let count = vals.count
            guard count >= 2 else {
                let midY = h - 2
                var baseline = Path()
                baseline.move(to: CGPoint(x: 0, y: midY))
                baseline.addLine(to: CGPoint(x: w, y: midY))
                ctx.stroke(baseline, with: .color(accent.opacity(0.35)), lineWidth: 1.2)
                return
            }

            let stepX = w / CGFloat(count - 1)
            let topPad: CGFloat = 2.0
            let botPad: CGFloat = 1.5
            let usableH = max(2, h - topPad - botPad)

            var pts: [CGPoint] = []
            pts.reserveCapacity(count)
            for i in 0..<count {
                let norm = hasSignal ? CGFloat(vals[i] / peak) : 0
                let y = h - botPad - norm * usableH
                pts.append(CGPoint(x: CGFloat(i) * stepX, y: y))
            }

            var linePath = Path()
            linePath.move(to: pts[0])
            for i in 1..<pts.count {
                let prev = pts[i - 1]
                let cur = pts[i]
                let midX = (prev.x + cur.x) * 0.5
                linePath.addCurve(
                    to: cur,
                    control1: CGPoint(x: midX, y: prev.y),
                    control2: CGPoint(x: midX, y: cur.y)
                )
            }

            var areaPath = linePath
            areaPath.addLine(to: CGPoint(x: w, y: h))
            areaPath.addLine(to: CGPoint(x: 0, y: h))
            areaPath.closeSubpath()

            ctx.fill(
                areaPath,
                with: .linearGradient(
                    Gradient(colors: [accent.opacity(0.26), accent.opacity(0.01)]),
                    startPoint: CGPoint(x: 0, y: 0),
                    endPoint: CGPoint(x: 0, y: h)
                )
            )
            ctx.stroke(linePath, with: .color(accent), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
        }
        .allowsHitTesting(false)
    }

    private func yesterdaySubtitle(today: UInt64, yesterday: UInt64) -> String {
        if yesterday == 0 { return "暂无昨日对比" }
        let d = Fmt.deltaPercentText(today: today, yesterday: yesterday)
        return "较昨日同时段 \(d.text)"
    }

    // MARK: - 3. 全宽实时速率趋势图（独立订阅 LiveRateState，每 1~2s 仅刷新此单卡，其余 6 张卡片零重算）

    private var realtimeChartCard: some View {
        OverviewRealtimeTrendCard(
            live: appState.live,
            chartStyle: $appState.settings.chartStyle,
            realtimeScope: $appState.settings.rateScope,
            realtimeMinutes: $realtimeMinutes,
            initialHoveredRatePoint: initialHoveredRatePoint
        )
    }

    // MARK: - 4. 底部两栏：左 今日 24h 分布 + 右 上传构成（环形图 + 按分类条形图 + 口径说明）

    private var bottomChartsRow: some View {
        HStack(alignment: .top, spacing: DS.Space.md) {
            hourlyBarCard
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            uploadCompositionCard
                .frame(width: appState.dashboardWindowWidth < 1080 ? 326 : 352)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var hourlyBarCard: some View {
        let hasAnyTraffic = appState.todayHourlyPoints.contains { $0.bucket.wanUp > 0 || $0.bucket.wanDown > 0 }

        return DSCard(padding: DS.Space.md) {
            VStack(alignment: .leading, spacing: DS.Space.sm) {
                HStack(spacing: DS.Space.xs) {
                    Text("今日分时流量")
                        .font(DS.Typography.sectionTitle)
                        .lineLimit(1)
                        .fixedSize()
                    if appState.dashboardWindowWidth >= 1060 {
                        Text("点击柱状图查看对应时段明细")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                    Spacer()
                    HStack(spacing: DS.Space.sm) {
                        legendDot(title: "上传", color: DS.Colors.upload)
                        legendDot(title: "下载", color: DS.Colors.download)
                    }
                    .fixedSize()
                }
                .frame(height: 22)

                if !hasAnyTraffic {
                    DSEmptyStateView(
                        symbol: "chart.bar.xaxis",
                        title: "今日暂无分时流量数据",
                        message: "产生公网传输后，将按小时展示今日上传与下载流量分布。"
                    )
                } else {
                    Chart {
                        ForEach(appState.todayHourlyPoints) { pt in
                            let hIndex = Int(pt.hourLabel.prefix(2)) ?? 0
                            BarMark(
                                x: .value("小时", hIndex),
                                y: .value("字节", Double(pt.bucket.wanUp)),
                                width: .fixed(6)
                            )
                            .foregroundStyle(DS.Colors.uploadGradient)
                            .position(by: .value("方向", "公网上传"))
                            .cornerRadius(3)

                            BarMark(
                                x: .value("小时", hIndex),
                                y: .value("字节", Double(pt.bucket.wanDown)),
                                width: .fixed(6)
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
                                        if DSScrollActivityMonitor.shared.isLiveScrolling {
                                            if hoveredHour != nil {
                                                hoveredHour = nil
                                            }
                                            return
                                        }
                                        switch phase {
                                        case .active(let loc):
                                            if let plotFrame = proxy.plotFrame {
                                                let plotRect = geo[plotFrame]
                                                let x = loc.x - plotRect.origin.x
                                                if x >= -4 && x <= plotRect.width + 4,
                                                   let hVal: Double = proxy.value(atX: min(max(0, x), plotRect.width)) {
                                                    let idx = min(23, max(0, Int(round(hVal))))
                                                    if idx < appState.todayHourlyPoints.count {
                                                        let nextH = appState.todayHourlyPoints[idx]
                                                        if hoveredHour?.id != nextH.id {
                                                            hoveredHour = nextH
                                                        }
                                                    }
                                                } else if hoveredHour != nil {
                                                    hoveredHour = nil
                                                }
                                            }
                                        case .ended:
                                            if hoveredHour != nil {
                                                hoveredHour = nil
                                            }
                                        }
                                    }
                                    .onTapGesture {
                                        if let h = hoveredHour {
                                            triggerHourDrilldown(h)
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
                HStack(spacing: 5) {
                    Text("今日上传构成")
                        .font(DS.Typography.sectionTitle)
                        .lineLimit(1)
                    DSInfoTipIcon(
                        text: "局域网传输（如 NAS 共享、隔空投送）不计入宽带账单；系统与未归类包含未运行期间的网卡差额及底层协议开销",
                        id: "ov_comp_tip"
                    )
                    Spacer()
                    Text(verbatim: "接口总计 ↑ \(Fmt.bytes(denom))")
                        .font(DS.Typography.monoCaption)
                        .monospacedDigit()
                        .lineLimit(1)
                        .foregroundStyle(.secondary)
                        .fixedSize()
                }
                .frame(height: 22)

                // 上半部：公网 / 局域网 / 未归类 环形图 + 三口径明细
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
                    .frame(width: 86, height: 86)

                    VStack(spacing: 6) {
                        ForEach(uploadSlices) { s in
                            let pct = denom > 0 ? (Double(s.bytes) / Double(denom) * 100.0) : 0
                            HStack(spacing: 5) {
                                Circle().fill(s.color).frame(width: 6.5, height: 6.5)
                                Text(verbatim: s.category)
                                    .font(DS.Typography.secondary)
                                    .lineLimit(1)
                                Spacer(minLength: 2)
                                Text(verbatim: Fmt.bytes(s.bytes))
                                    .font(DS.Typography.monoCaption)
                                    .monospacedDigit()
                                    .lineLimit(1)
                                    .fontWeight(.medium)
                                    .frame(width: 62, alignment: .trailing)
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

                Divider().opacity(0.55)

                // 下半部：A5 公网上传按分类条形图
                HStack {
                    Text("上传应用分类")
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
                    Text("今日暂无分类数据")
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

    private func triggerHourDrilldown(_ point: HourlyTrafficPoint) {
        let hTs = point.hourTs
        let hEnd = hTs + 3600
        let hIdx = Int(point.hourLabel.prefix(2)) ?? 0
        let slotTitle = String(format: "今日 %02d:00–%02d:59 流量明细", hIdx, hIdx)
        selectedHourTs = hTs
        isLoadingDrilldown = true

        if drilldownSnapshot == nil {
            drilldownSnapshot = Database.TimeMachineDrilldownSnapshot(
                id: "ov_hr_\(hTs)",
                title: slotTitle,
                subtitle: "正在加载该时段的应用与访问去向…",
                bucket: point.bucket,
                topApps: [],
                topDestinations: []
            )
        }

        let loc = appState.locationFilter
        let overrides = appState.settings.appCategoryOverrides
        appState.collector.flushPendingAsync {
            appState.db.queryTimeMachineSlotAsync(
                slotId: "ov_hr_\(hTs)",
                title: slotTitle,
                subtitle: "该时段内的主要公网应用与访问去向",
                from: hTs,
                to: hEnd,
                locationFilter: loc,
                categoryOverrides: overrides
            ) { snap in
                withAnimation(.easeOut(duration: 0.16)) {
                    drilldownSnapshot = snap
                    isLoadingDrilldown = false
                }
            }
        }
    }

    // MARK: - 6. 原生宽带测速 & 负载延迟检测 + 诊断信息复制（独立订阅 SpeedTestService，测速进度零连带重排）

    private var speedTestAndDiagnosticsCard: some View {
        OverviewSpeedTestAndDiagCard(
            appState: appState,
            speedTest: appState.speedTest,
            copiedDiagSnapshot: $copiedDiagSnapshot
        )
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

private struct OverviewSpeedTestAndDiagCard: View {
    @ObservedObject var appState: AppState
    @ObservedObject var speedTest: SpeedTestService
    @Binding var copiedDiagSnapshot: Bool
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let st = speedTest
        let primaryBSD = appState.diagnostics.detail(for: appState.diagnostics.primaryInterfaceKind).bsdName

        DSCard(padding: DS.Space.md) {
            VStack(alignment: .leading, spacing: DS.Space.sm) {
                HStack(spacing: DS.Space.sm) {
                    Image(systemName: "gauge.with.dots.needle.67percent")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(DS.Colors.download)

                    VStack(alignment: .leading, spacing: 2) {
                        Text("带宽与延迟测速")
                            .font(DS.Typography.sectionTitle)
                            .lineLimit(1)
                        Text("测量当前网络的上下行带宽与满载响应表现，排查高速上传引起的网络卡顿")
                            .font(DS.Typography.secondary)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 8)

                    Toggle("绕过代理直连", isOn: Binding(
                        get: { st.bindPhysicalInterface },
                        set: { st.bindPhysicalInterface = $0 }
                    ))
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .font(DS.Typography.secondary)
                    .fixedSize()
                    .disabled(st.isRunning)

                    Button {
                        _ = NetworkDiagnosticsService.copyDiagnosticSnapshotToClipboard(appState: appState)
                        copiedDiagSnapshot = true
                        Task { @MainActor in
                            try? await Task.sleep(nanoseconds: 1_500_000_000)
                            copiedDiagSnapshot = false
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: copiedDiagSnapshot ? "checkmark.circle.fill" : "doc.on.clipboard")
                                .font(.system(size: 11))
                                .foregroundStyle(copiedDiagSnapshot ? DS.Colors.statusNormal : .secondary)
                            Text(copiedDiagSnapshot ? "已复制诊断信息" : "复制诊断信息")
                                .font(.system(size: 11.5, weight: .medium))
                        }
                        .padding(.horizontal, 9)
                        .frame(height: 28)
                        .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
                                .strokeBorder(DS.Colors.cardBorder(colorScheme), lineWidth: 0.8)
                        )
                    }
                    .buttonStyle(.plain)
                    .fixedSize()

                    if st.isRunning {
                        Button(role: .cancel) {
                            st.cancelTest()
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "stop.fill")
                                    .font(.system(size: 10.5))
                                Text("停止测速")
                                    .font(.system(size: 11.5, weight: .semibold))
                            }
                            .padding(.horizontal, 10)
                            .frame(height: 28)
                            .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
                                    .strokeBorder(DS.Colors.cardBorder(colorScheme), lineWidth: 0.8)
                            )
                        }
                        .buttonStyle(.plain)
                        .fixedSize()
                    } else {
                        Button {
                            st.startTest(preferredPhysicalBSD: primaryBSD)
                        } label: {
                            HStack(spacing: 4.5) {
                                Image(systemName: "bolt.horizontal.fill")
                                    .font(.system(size: 11, weight: .semibold))
                                Text(st.latestResult == nil ? "开始测速" : "重新测速")
                                    .font(.system(size: 11.5, weight: .semibold))
                            }
                            .foregroundStyle(.white)
                            .padding(.horizontal, 11)
                            .frame(height: 28)
                            .background(DS.Colors.downloadGradient, in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .fixedSize()
                    }
                }

                if st.isRunning {
                    VStack(alignment: .leading, spacing: 5) {
                        ProgressView(value: st.progressFraction)
                            .tint(DS.Colors.download)
                        Text(verbatim: st.bindPhysicalInterface && !primaryBSD.isEmpty
                             ? "正在通过 \(primaryBSD) 接口测量上下行带宽与满载延迟（约 12 秒）…"
                             : "正在通过默认路由测量上下行带宽与满载延迟（约 12 秒）…")
                            .font(DS.Typography.secondary)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.top, 2)
                } else if let err = st.errorMessage {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(DS.Colors.statusNotice)
                        Text(verbatim: err)
                            .font(DS.Typography.secondary)
                            .foregroundStyle(.secondary)
                    }
                } else if let res = st.latestResult {
                    Divider().opacity(0.55)
                    HStack(spacing: DS.Space.md) {
                        speedMetricBlock(
                            title: "下载带宽",
                            value: Fmt.menuRate(res.downloadBytesPerSec),
                            sub: String(format: "%.1f Mbps", res.downloadMbps),
                            tint: DS.Colors.download
                        )
                        Divider().frame(height: 36)
                        speedMetricBlock(
                            title: "上传带宽",
                            value: Fmt.menuRate(res.uploadBytesPerSec),
                            sub: String(format: "%.1f Mbps", res.uploadMbps),
                            tint: DS.Colors.upload
                        )
                        Divider().frame(height: 36)
                        speedMetricBlock(
                            title: "负载响应度",
                            hintText: "RPM (每分钟往返响应次数) 衡量满载下载/上传时网络是否卡顿；数值越低说明路由器排队膨胀 (Bufferbloat) 越严重，视频会议与游戏易跳 Ping。",
                            hintId: "ov_hint_rpm",
                            value: "\(res.responsivenessRPM) RPM",
                            sub: res.baseRTTMs != nil ? String(format: "空闲延迟 %.0f ms", res.baseRTTMs!) : res.interfaceName,
                            tint: res.level.color
                        )
                        Divider().frame(height: 36)
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                DSStatusBadge(level: res.level, customText: res.bufferbloatGrade)
                                Text(verbatim: "\(res.interfaceName) · \(Fmt.timeHMFormatter.string(from: res.timestamp))")
                                    .font(DS.Typography.monoCaption)
                                    .foregroundStyle(.tertiary)
                            }
                            Text(verbatim: res.adviceText)
                                .font(DS.Typography.secondary)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        }
    }

    private func speedMetricBlock(title: String, hintText: String? = nil, hintId: String = "", value: String, sub: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 3.5) {
                Text(verbatim: title)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
                if let hintText, !hintId.isEmpty {
                    DSInfoHint(text: hintText, id: hintId)
                }
            }
            Text(verbatim: value)
                .font(.system(size: 17, weight: .bold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(tint)
            Text(verbatim: sub)
                .font(DS.Typography.monoCaption)
                .monospacedDigit()
                .foregroundStyle(.tertiary)
        }
        .frame(minWidth: 118, alignment: .leading)
    }
}

private struct OverviewRealtimeTrendCard: View {
    @ObservedObject var live: LiveRateState
    @Binding var chartStyle: PopoverChartStyle
    @Binding var realtimeScope: RateScopeMode
    @Binding var realtimeMinutes: Int
    @State private var hoveredRatePoint: RatePoint?

    init(
        live: LiveRateState,
        chartStyle: Binding<PopoverChartStyle>,
        realtimeScope: Binding<RateScopeMode>,
        realtimeMinutes: Binding<Int>,
        initialHoveredRatePoint: RatePoint? = nil
    ) {
        self.live = live
        self._chartStyle = chartStyle
        self._realtimeScope = realtimeScope
        self._realtimeMinutes = realtimeMinutes
        self._hoveredRatePoint = State(initialValue: initialHoveredRatePoint)
    }

    private var filteredRealtimePoints: [RatePoint] {
        let cutoff = Date().addingTimeInterval(TimeInterval(-realtimeMinutes * 60))
        let raw = live.rateHistory.filter { $0.date >= cutoff }
        let pts = raw.isEmpty ? live.rateHistory : raw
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

    var body: some View {
        let curUp = realtimeScope == .wanOnly ? live.wanUpRate : live.totalUpRate
        let curDown = realtimeScope == .wanOnly ? live.wanDownRate : live.totalDownRate
        let isMirrored = chartStyle == .centeredBars
        let points = filteredRealtimePoints

        DSCard(padding: DS.Space.md) {
            VStack(alignment: .leading, spacing: DS.Space.sm) {
                HStack(alignment: .center, spacing: DS.Space.xs) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("实时速率趋势")
                            .font(DS.Typography.sectionTitle)
                            .lineLimit(1)
                            .fixedSize()
                        HStack(spacing: DS.Space.sm) {
                            HStack(spacing: 4) {
                                Circle().fill(DS.Colors.upload).frame(width: 6.5, height: 6.5)
                                Text(verbatim: "上传 \(Fmt.rate(curUp)) (\(Fmt.mbps(curUp)))")
                                    .font(DS.Typography.monoSmall)
                                    .monospacedDigit()
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.75)
                                    .foregroundStyle(DS.Colors.upload)
                                    .frame(width: 136, alignment: .leading)
                            }
                            HStack(spacing: 4) {
                                Circle().fill(DS.Colors.download).frame(width: 6.5, height: 6.5)
                                Text(verbatim: "下载 \(Fmt.rate(curDown)) (\(Fmt.mbps(curDown)))")
                                    .font(DS.Typography.monoSmall)
                                    .monospacedDigit()
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.75)
                                    .foregroundStyle(DS.Colors.download)
                                    .frame(width: 136, alignment: .leading)
                            }
                        }
                    }

                    Spacer(minLength: DS.Space.xxs)

                    HStack(spacing: 6) {
                        DSSegmentedControl(
                            selection: $chartStyle,
                            options: [
                                DSSegmentedOption(.centeredBars, "频谱"),
                                DSSegmentedOption(.smoothArea, "曲线")
                            ],
                            height: 25,
                            fontSize: 11,
                            horizontalPadding: 8
                        )

                        DSSegmentedControl(
                            selection: $realtimeScope,
                            options: [
                                DSSegmentedOption(.wanOnly, "公网"),
                                DSSegmentedOption(.totalInterface, "全部")
                            ],
                            height: 25,
                            fontSize: 11,
                            horizontalPadding: 8
                        )

                        DSSegmentedControl(
                            selection: $realtimeMinutes,
                            options: [
                                DSSegmentedOption(1, "1m"),
                                DSSegmentedOption(5, "5m"),
                                DSSegmentedOption(10, "10m")
                            ],
                            height: 25,
                            fontSize: 11,
                            horizontalPadding: 7.5
                        )
                    }
                }
                .frame(height: 38)

                if isMirrored {
                    DSCenteredMirroredRateChart(
                        points: points,
                        windowSeconds: TimeInterval(realtimeMinutes * 60),
                        scope: realtimeScope,
                        axisSide: .leading,
                        showBottomTimeAxis: true,
                        externalHoveredPoint: hoveredRatePoint
                    )
                    .frame(height: 152)
                } else {
                    Chart {
                        ForEach(points) { pt in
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
                                        if DSScrollActivityMonitor.shared.isLiveScrolling {
                                            if hoveredRatePoint != nil {
                                                hoveredRatePoint = nil
                                            }
                                            return
                                        }
                                        switch phase {
                                        case .active(let loc):
                                            if let plotFrame = proxy.plotFrame {
                                                let plotRect = geo[plotFrame]
                                                let x = loc.x - plotRect.origin.x
                                                if x >= -4 && x <= plotRect.width + 4,
                                                   let date: Date = proxy.value(atX: min(max(0, x), plotRect.width)) {
                                                    let nextPt = points.min(by: {
                                                        abs($0.date.timeIntervalSince(date)) < abs($1.date.timeIntervalSince(date))
                                                    })
                                                    if hoveredRatePoint?.id != nextPt?.id {
                                                        hoveredRatePoint = nextPt
                                                    }
                                                } else if hoveredRatePoint != nil {
                                                    hoveredRatePoint = nil
                                                }
                                            }
                                        case .ended:
                                            if hoveredRatePoint != nil {
                                                hoveredRatePoint = nil
                                            }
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
}
