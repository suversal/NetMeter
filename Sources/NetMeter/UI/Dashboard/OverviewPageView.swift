import Charts
import SwiftUI

/// B3 概览页（对称上下行指标体系：A1 今日结论 + 近 7 日上下行对比 → 4 张对称核心指标卡 → 全宽多跨度趋势图 1m..30天 → 24h 分时分布 + 可切换上传/下载构成 → 隐私安全的带宽与延迟测速）
struct OverviewPageView: View {
    @ObservedObject var appState: AppState
    @Environment(\.colorScheme) private var colorScheme

    enum CompositionDirection: String, CaseIterable, Identifiable {
        case upload = "上传"
        case download = "下载"
        var id: String { rawValue }
    }

    @State private var trendWindow: OverviewTrendWindow = .m5
    @State private var historicalTrendPoints: [OverviewTrendPoint] = []
    @State private var compositionDirection: CompositionDirection = .upload
    private let initialHoveredHour: HourlyTrafficPoint?
    private let initialHoveredRatePoint: RatePoint?
    @State private var showAllInsightRules: Bool = false
    @State private var drilldownSnapshot: Database.TimeMachineDrilldownSnapshot? = nil
    @State private var isLoadingDrilldown: Bool = false
    @State private var selectedHourTs: Int? = nil
    @State private var copiedDiagSnapshot: Bool = false

    private static let compactRangeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .autoupdatingCurrent
        f.dateFormat = "MM/dd"
        return f
    }()

    init(
        appState: AppState,
        initialHoveredRatePoint: RatePoint? = nil,
        initialHoveredHour: HourlyTrafficPoint? = nil
    ) {
        self.appState = appState
        self.initialHoveredRatePoint = initialHoveredRatePoint
        self.initialHoveredHour = initialHoveredHour
    }

    private struct DonutSlice: Identifiable {
        let id: String
        let category: String
        let bytes: UInt64
        let color: Color
    }

    private var compositionSlices: [DonutSlice] {
        let t = appState.todayBucket
        switch compositionDirection {
        case .upload:
            return [
                DonutSlice(id: "wan_up", category: "公网上传", bytes: t.wanUp, color: DS.Colors.upload),
                DonutSlice(id: "lan_up", category: "局域网上传", bytes: t.lanUp, color: DS.Colors.lan),
                DonutSlice(id: "unc_up", category: "系统与未归类", bytes: t.unclassifiedUp, color: DS.Colors.unclassified.opacity(0.55)),
            ]
        case .download:
            return [
                DonutSlice(id: "wan_down", category: "公网下载", bytes: t.wanDown, color: DS.Colors.download),
                DonutSlice(id: "lan_down", category: "局域网下载", bytes: t.lanDown, color: DS.Colors.lan),
                DonutSlice(id: "unc_down", category: "系统与未归类", bytes: t.unclassifiedDown, color: DS.Colors.unclassified.opacity(0.55)),
            ]
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DS.Space.md) {
                if !appState.nettopAvailable {
                    degradedWarningBanner
                }

                // 1. 顶部 Hero 区：左 A1 洞察结论卡片 + 右 今日公网上下行 vs 近 7 日均值对称对比
                heroSection

                // 2. 关键数字：一行 4 张对称双指标卡片（今日公网 ↑↓、周期公网 ↑↓ 含起止日期与范围切换、空闲时段 ↑↓、局域网传输 ↑↓）
                kpiCardsRow

                // 3. 全宽趋势图（支持 1m / 5m / 10m 实时频谱与 1h / 7h / 1天 / 7天 / 14天 / 30天历史趋势）
                realtimeChartCard

                // 4. 底部两栏：左 今日 24h 分布（支持点击时光机下钻） + 右 今日流量构成（支持上传/下载切换）
                bottomChartsRow

                // 5. 流量时光机下钻面板（点击 24h 柱状图或趋势图某时段后展开）
                if let snap = drilldownSnapshot {
                    TimeMachineDrilldownCard(
                        appState: appState,
                        snapshot: snap,
                        isLoading: isLoadingDrilldown,
                        onClose: {
                            withAnimation(DS.Motion.panelTransition) {
                                drilldownSnapshot = nil
                                selectedHourTs = nil
                            }
                        }
                    )
                }

                // 6. 原生宽带测速 & Bufferbloat 负载响应度体检（含隐私安全的地区/运营商/测速节点展示）
                speedTestAndDiagnosticsCard
            }
            .padding(DS.Space.md)
        }
        .onChange(of: appState.settings.selectedLocationFilterKey) { _, _ in
            drilldownSnapshot = nil
            selectedHourTs = nil
            reloadHistoricalTrendIfNeeded()
        }
        .onChange(of: trendWindow) { _, _ in
            reloadHistoricalTrendIfNeeded()
        }
        .onChange(of: appState.dbFlushGeneration) { _, _ in
            if !trendWindow.isLiveRateWindow {
                reloadHistoricalTrendIfNeeded()
            }
        }
    }

    private func reloadHistoricalTrendIfNeeded() {
        guard !trendWindow.isLiveRateWindow else { return }
        let targetWin = trendWindow
        let loc = appState.locationFilter
        appState.db.queryOverviewTrendSeriesAsync(window: targetWin, locationFilter: loc) { pts in
            guard trendWindow == targetWin else { return }
            historicalTrendPoints = mergeLiveTodayIntoTrendPoints(pts, window: targetWin)
        }
    }

    private func mergeLiveTodayIntoTrendPoints(_ pts: [OverviewTrendPoint], window: OverviewTrendWindow) -> [OverviewTrendPoint] {
        guard var last = pts.last else { return pts }
        var copy = pts
        switch window {
        case .d14, .d30:
            let live = appState.todayBucket
            last.bucket = TrafficBucket(
                wanUp: max(last.bucket.wanUp, live.wanUp),
                wanDown: max(last.bucket.wanDown, live.wanDown),
                lanUp: max(last.bucket.lanUp, live.lanUp),
                lanDown: max(last.bucket.lanDown, live.lanDown),
                totalUp: max(last.bucket.totalUp, live.totalUp),
                totalDown: max(last.bucket.totalDown, live.totalDown),
                idleWanUp: max(last.bucket.idleWanUp, live.idleWanUp),
                idleWanDown: max(last.bucket.idleWanDown, live.idleWanDown)
            )
            copy[copy.count - 1] = last
        case .d1:
            if let liveCurHr = appState.todayHourlyPoints.first(where: { $0.hourTs == last.slotTs }) {
                last.bucket = TrafficBucket(
                    wanUp: max(last.bucket.wanUp, liveCurHr.bucket.wanUp),
                    wanDown: max(last.bucket.wanDown, liveCurHr.bucket.wanDown),
                    lanUp: max(last.bucket.lanUp, liveCurHr.bucket.lanUp),
                    lanDown: max(last.bucket.lanDown, liveCurHr.bucket.lanDown),
                    totalUp: max(last.bucket.totalUp, liveCurHr.bucket.totalUp),
                    totalDown: max(last.bucket.totalDown, liveCurHr.bucket.totalDown),
                    idleWanUp: max(last.bucket.idleWanUp, liveCurHr.bucket.idleWanUp),
                    idleWanDown: max(last.bucket.idleWanDown, liveCurHr.bucket.idleWanDown)
                )
                copy[copy.count - 1] = last
            }
        default:
            break
        }
        return copy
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

    // MARK: - 1. 顶部 Hero 区（A1 结论卡片 + 今日上下行 vs 近 7 日均值对称对比）

    private var heroSection: some View {
        HStack(alignment: .top, spacing: DS.Space.md) {
            insightHeroCard
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            todayVs7DayAvgCard
                .frame(width: appState.dashboardWindowWidth < 1080 ? 296 : 332)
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
                        .dsPointingHand()
                    }

                    Spacer()

                    if insight.items.count > 3 {
                        Button(showAllInsightRules ? "收起" : "查看全部 \(insight.items.count) 项") {
                            withAnimation(DS.Motion.panelTransition) {
                                showAllInsightRules.toggle()
                            }
                        }
                        .buttonStyle(.plain)
                        .dsPointingHand()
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
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .topLeading)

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
        let todayDown = appState.todayBucket.wanDown
        let avg7Up = appState.dailyInsight.avg7DayWanUp
        let avg7Down = appState.dailyInsight.avg7DayWanDown
        let maxUpBar = Double(max(1, max(todayUp, avg7Up)))
        let maxDownBar = Double(max(1, max(todayDown, avg7Down)))

        return DSCard(padding: DS.Space.md, hoverable: true) {
            VStack(alignment: .leading, spacing: DS.Space.sm) {
                HStack {
                    Text("近 7 日日均对比")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer()
                    Text("公网 ↑ / ↓")
                        .font(.system(size: 10, weight: .medium, design: .rounded))
                        .foregroundStyle(.tertiary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(DS.Colors.subtleFill(colorScheme), in: Capsule())
                        .fixedSize()
                }
                .frame(height: 20)

                VStack(alignment: .leading, spacing: 8) {
                    miniComparisonBarRow(
                        label: "上传 vs 7日均 (\(avg7Up > 0 ? Fmt.bytes(avg7Up) : "统计中"))",
                        valueText: "↑ \(Fmt.bytes(todayUp))",
                        ratio: avg7Up > 0 ? min(1.0, Double(todayUp) / maxUpBar) : (todayUp > 0 ? 0.65 : 0.06),
                        baselineRatio: avg7Up > 0 ? min(1.0, Double(avg7Up) / maxUpBar) : nil,
                        fill: AnyShapeStyle(DS.Colors.uploadGradient),
                        valueTint: DS.Colors.upload
                    )

                    miniComparisonBarRow(
                        label: "下载 vs 7日均 (\(avg7Down > 0 ? Fmt.bytes(avg7Down) : "统计中"))",
                        valueText: "↓ \(Fmt.bytes(todayDown))",
                        ratio: avg7Down > 0 ? min(1.0, Double(todayDown) / maxDownBar) : (todayDown > 0 ? 0.65 : 0.06),
                        baselineRatio: avg7Down > 0 ? min(1.0, Double(avg7Down) / maxDownBar) : nil,
                        fill: AnyShapeStyle(DS.Colors.downloadChartGradient),
                        valueTint: DS.Colors.download
                    )

                    if let dailyQ = appState.settings.dailyWanUploadQuotaGB, dailyQ.isFinite, dailyQ > 0 {
                        let dailyQBytes = dailyQ * 1_000_000_000.0
                        let qRatio = Double(todayUp) / dailyQBytes
                        let qTint = qRatio >= 1.0 ? DS.Colors.statusAnomaly : (qRatio >= 0.8 ? DS.Colors.statusNotice : DS.Colors.upload)
                        let qLabel = dailyQ.truncatingRemainder(dividingBy: 1) == 0 ? "\(Int(dailyQ))" : String(format: "%.1f", dailyQ)
                        miniComparisonBarRow(
                            label: "每日上传配额 \(qLabel) GB",
                            valueText: String(format: "%.0f%%", min(999, qRatio * 100)),
                            ratio: qRatio,
                            baselineRatio: nil,
                            fill: AnyShapeStyle(qTint),
                            valueTint: qTint
                        )
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    private func miniComparisonBarRow(
        label: String,
        valueText: String,
        ratio: Double,
        baselineRatio: Double?,
        fill: AnyShapeStyle,
        valueTint: Color
    ) -> some View {
        VStack(alignment: .leading, spacing: 3.5) {
            HStack(spacing: 4) {
                Text(verbatim: label)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.88)
                Spacer(minLength: 4)
                Text(verbatim: valueText)
                    .font(DS.Typography.monoCaption)
                    .fontWeight(.semibold)
                    .monospacedDigit()
                    .lineLimit(1)
                    .foregroundStyle(valueTint)
                    .fixedSize()
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.07))
                    Capsule()
                        .fill(fill)
                        .frame(width: max(5, geo.size.width * min(1.0, max(0, ratio))))
                    if let base = baselineRatio, base > 0 {
                        RoundedRectangle(cornerRadius: 1)
                            .fill(Color.primary.opacity(0.45))
                            .frame(width: 2, height: 9)
                            .offset(x: min(max(2, geo.size.width * CGFloat(base) - 1), max(2, geo.size.width - 3)))
                    }
                }
            }
            .frame(height: 6)
        }
    }

    // MARK: - 2. 关键数字一行 4 张对称双指标卡片

    private var kpiCardsRow: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: DS.Space.sm), count: 4), spacing: DS.Space.sm) {
            todayWanSymmetricCard
            cycleWanSymmetricCard
            idleWanSymmetricCard
            lanSymmetricCard
        }
    }

    private var todayWanSymmetricCard: some View {
        let t = appState.todayBucket
        let y = appState.yesterdaySamePeriodBucket
        let upDelta = Fmt.deltaPercentText(today: t.wanUp, yesterday: y.wanUp)
        let downDelta = Fmt.deltaPercentText(today: t.wanDown, yesterday: y.wanDown)
        let footerText: String = {
            if y.wanUp == 0 && y.wanDown == 0 {
                return "暂无昨日同时段对比数据"
            }
            return "较昨日 ↑\(upDelta.text) · ↓\(downDelta.text)"
        }()

        return DSCard(padding: DS.Space.md, hoverable: true) {
            VStack(alignment: .leading, spacing: DS.Space.xs) {
                HStack(spacing: 4) {
                    Text("今日公网流量")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    DSInfoHint(
                        text: "今日访问外部互联网产生的真实上传与下载流量（已自动剔除局域网 NAS / 隔空投送内网传输）。",
                        id: "ov_hint_today_wan"
                    )
                    Spacer(minLength: 0)
                }
                .frame(height: 20)

                dualMetricColumns(
                    upBytes: t.wanUp,
                    downBytes: t.wanDown,
                    upTint: DS.Colors.upload,
                    downTint: DS.Colors.download
                )

                dualMiniSparkline(
                    upSeries: appState.todayHourlyPoints.map { Double($0.bucket.wanUp) },
                    downSeries: appState.todayHourlyPoints.map { Double($0.bucket.wanDown) }
                )
                .frame(height: 22)

                Text(verbatim: footerText)
                    .font(DS.Typography.secondary)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    private var activeCycleInfo: (bucket: TrafficBucket, rangeText: String, modeLabel: String) {
        let cal = Calendar.autoupdatingCurrent
        let now = Date()
        let mode = appState.settings.overviewCycleMode
        switch mode {
        case .billingCycle:
            let r = TimeBucket.billingCycleRange(now: now, startDay: appState.settings.billingStartDay, calendar: cal)
            let inclusiveEnd = cal.date(byAdding: .day, value: -1, to: r.end) ?? r.end
            let rangeStr = "\(Self.compactRangeFormatter.string(from: r.start))–\(Self.compactRangeFormatter.string(from: inclusiveEnd))"
            let label = appState.settings.billingStartDay == 1 ? "本账单周期" : "账单期(\(appState.settings.billingStartDay)日起)"
            return (appState.billingCycleBucket, rangeStr, label)
        case .calendarMonth:
            let r = TimeBucket.startOfMonth(now, calendar: cal)
            let inclusiveEnd = cal.date(byAdding: .day, value: -1, to: r.end) ?? r.end
            let rangeStr = "\(Self.compactRangeFormatter.string(from: r.start))–\(Self.compactRangeFormatter.string(from: inclusiveEnd))"
            return (appState.currentMonthBucket, rangeStr, "本自然月")
        case .last7Days:
            let start = cal.date(byAdding: .day, value: -6, to: cal.startOfDay(for: now)) ?? now
            let rangeStr = "\(Self.compactRangeFormatter.string(from: start))–\(Self.compactRangeFormatter.string(from: now))"
            return (appState.last7DaysBucket, rangeStr, "近 7 天")
        case .last30Days:
            let start = cal.date(byAdding: .day, value: -29, to: cal.startOfDay(for: now)) ?? now
            let rangeStr = "\(Self.compactRangeFormatter.string(from: start))–\(Self.compactRangeFormatter.string(from: now))"
            return (appState.last30DaysBucket, rangeStr, "近 30 天")
        }
    }

    private var cycleWanSymmetricCard: some View {
        let info = activeCycleInfo
        let cyc = info.bucket
        let upQuotaGB = (appState.settings.monthlyWanUploadQuotaGB ?? 0)
        let downQuotaGB = (appState.settings.monthlyWanDownloadQuotaGB ?? 0)
        let hasUpQuota = upQuotaGB.isFinite && upQuotaGB > 0
        let hasDownQuota = downQuotaGB.isFinite && downQuotaGB > 0

        let footerText: String = {
            if hasUpQuota && hasDownQuota {
                let uPct = Int(round(min(999, Double(cyc.wanUp) / (upQuotaGB * 1e9) * 100)))
                let dPct = Int(round(min(999, Double(cyc.wanDown) / (downQuotaGB * 1e9) * 100)))
                return "配额进度 ↑\(uPct)% · ↓\(dPct)%（\(info.rangeText)）"
            } else if hasUpQuota {
                let uPct = Int(round(min(999, Double(cyc.wanUp) / (upQuotaGB * 1e9) * 100)))
                return String(format: "上传配额 %.0f GB 已用 %d%%（%@）", upQuotaGB, uPct, info.rangeText)
            } else if hasDownQuota {
                let dPct = Int(round(min(999, Double(cyc.wanDown) / (downQuotaGB * 1e9) * 100)))
                return String(format: "下载配额 %.0f GB 已用 %d%%（%@）", downQuotaGB, dPct, info.rangeText)
            }
            return "统计区间 \(info.rangeText) · 点击标题切换周期"
        }()

        return DSCard(padding: DS.Space.md, hoverable: true) {
            VStack(alignment: .leading, spacing: DS.Space.xs) {
                HStack(spacing: 4) {
                    Menu {
                        Section("切换周期统计范围") {
                            ForEach(OverviewCycleMode.allCases) { mode in
                                Button {
                                    appState.settings.overviewCycleMode = mode
                                } label: {
                                    HStack {
                                        Text(mode.title)
                                        if appState.settings.overviewCycleMode == mode {
                                            Image(systemName: "checkmark")
                                        }
                                    }
                                }
                            }
                        }
                        Menu("账单周期起始日（当前每月 \(appState.settings.billingStartDay) 日）") {
                            ForEach([1, 5, 10, 15, 20, 25], id: \.self) { day in
                                Button("每月 \(day) 日起算") {
                                    appState.settings.billingStartDay = day
                                    appState.settings.overviewCycleMode = .billingCycle
                                }
                            }
                        }
                        Divider()
                        Button("在设置中配置月度流量配额…") {
                            appState.selectedDashboardSection = .settings
                        }
                    } label: {
                        HStack(spacing: 3) {
                            Text(verbatim: info.modeLabel)
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.system(size: 8.5, weight: .semibold))
                                .foregroundStyle(.tertiary)
                        }
                        .contentShape(Rectangle())
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .dsPointingHand()

                    Spacer(minLength: 2)

                    Text(verbatim: info.rangeText)
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 5.5)
                        .padding(.vertical, 1.5)
                        .background(DS.Colors.subtleFill(colorScheme), in: Capsule())
                        .lineLimit(1)
                        .fixedSize()
                }
                .frame(height: 20)

                HStack(alignment: .center, spacing: 6) {
                    dualMetricColumns(
                        upBytes: cyc.wanUp,
                        downBytes: cyc.wanDown,
                        upTint: DS.Colors.upload,
                        downTint: DS.Colors.download
                    )

                    if hasUpQuota {
                        let ratio = Double(cyc.wanUp) / (upQuotaGB * 1_000_000_000.0)
                        DSProgressRing(
                            progress: ratio,
                            size: 34,
                            lineWidth: 4,
                            tint: ratio >= 1.0 ? DS.Colors.statusAnomaly : (ratio >= 0.8 ? DS.Colors.statusNotice : DS.Colors.upload)
                        )
                    }
                }

                dualMiniSparkline(
                    upSeries: appState.monthDailyPoints.map { Double($0.bucket.wanUp) },
                    downSeries: appState.monthDailyPoints.map { Double($0.bucket.wanDown) }
                )
                .frame(height: 22)

                Text(verbatim: footerText)
                    .font(DS.Typography.secondary)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.84)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    private var idleWanSymmetricCard: some View {
        let t = appState.todayBucket
        let idleUp = t.idleWanUp
        let idleDown = t.idleWanDown
        let upPct = t.wanUp > 0 ? min(100, Int(round(Double(idleUp) / Double(max(1, t.wanUp)) * 100))) : 0
        let downPct = t.wanDown > 0 ? min(100, Int(round(Double(idleDown) / Double(max(1, t.wanDown)) * 100))) : 0
        let upTint = idleUp >= 200_000_000 ? DS.Colors.statusNotice : DS.Colors.upload
        let footerText = (idleUp > 0 || idleDown > 0)
            ? "占今日公网 ↑\(upPct)% · ↓\(downPct)%"
            : "空闲时段暂无公网活动"

        return DSCard(padding: DS.Space.md, hoverable: true) {
            VStack(alignment: .leading, spacing: DS.Space.xs) {
                HStack(spacing: 4) {
                    Text("空闲时段公网")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    DSInfoHint(
                        text: "当键鼠无操作超过空闲阈值或 Mac 锁屏后产生的公网上传与下载；用于排查无人值守时的云同步、更新包下载或异常后台回传。",
                        id: "ov_hint_idle_both"
                    )
                    Spacer(minLength: 2)
                    if appState.isUserIdle {
                        DSStatusBadge(level: .notice, customText: "空闲中")
                            .fixedSize()
                    } else {
                        Image(systemName: "moon.zzz")
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                    }
                }
                .frame(height: 20)

                dualMetricColumns(
                    upBytes: idleUp,
                    downBytes: idleDown,
                    upTint: upTint,
                    downTint: DS.Colors.download
                )

                GeometryReader { geo in
                    HStack(spacing: 6) {
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.primary.opacity(0.07))
                            Capsule()
                                .fill(upTint)
                                .frame(width: max(3, (geo.size.width - 6) * 0.5 * min(1.0, Double(idleUp) / Double(max(1, t.wanUp)))))
                        }
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.primary.opacity(0.07))
                            Capsule()
                                .fill(DS.Colors.download)
                                .frame(width: max(3, (geo.size.width - 6) * 0.5 * min(1.0, Double(idleDown) / Double(max(1, t.wanDown)))))
                        }
                    }
                }
                .frame(height: 5)
                .padding(.vertical, 8.5)

                Text(verbatim: footerText)
                    .font(DS.Typography.secondary)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    private var lanSymmetricCard: some View {
        let t = appState.todayBucket
        return DSCard(padding: DS.Space.md, hoverable: true) {
            VStack(alignment: .leading, spacing: DS.Space.xs) {
                HStack(spacing: 4) {
                    Text("局域网传输")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    DSInfoHint(
                        text: "家庭/办公室内网设备间（NAS、屏幕共享、隔空投送）上传与下载分开统计，均免计运营商宽带账单。",
                        id: "ov_hint_lan"
                    )
                    Spacer(minLength: 0)
                    Text("免计宽带")
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(DS.Colors.lan)
                        .padding(.horizontal, 5.5)
                        .padding(.vertical, 1)
                        .background(DS.Colors.lan.opacity(0.12), in: Capsule())
                        .fixedSize()
                }
                .frame(height: 20)

                dualMetricColumns(
                    upBytes: t.lanUp,
                    downBytes: t.lanDown,
                    upTint: DS.Colors.lan,
                    downTint: DS.Colors.lan.opacity(0.85)
                )

                miniSparkline(
                    series: appState.todayHourlyPoints.map { Double($0.bucket.lanUp &+ $0.bucket.lanDown) },
                    accent: DS.Colors.lan
                )
                .frame(height: 22)

                Text(verbatim: "未归类 ↑\(Fmt.bytes(t.unclassifiedUp)) · ↓\(Fmt.bytes(t.unclassifiedDown))")
                    .font(DS.Typography.secondary)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.84)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    private func dualMetricColumns(
        upBytes: UInt64,
        downBytes: UInt64,
        upTint: Color,
        downTint: Color
    ) -> some View {
        let numSize: CGFloat = appState.dashboardWindowWidth < 1100 ? 16.5 : 18.5
        return HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1.5) {
                Text("↑ 上传")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.tertiary)
                DSMetricBytesText(bytes: upBytes, size: numSize, color: upTint)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Divider()
                .frame(height: 28)
                .opacity(0.45)

            VStack(alignment: .leading, spacing: 1.5) {
                Text("↓ 下载")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.tertiary)
                DSMetricBytesText(bytes: downBytes, size: numSize, color: downTint)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func dualMiniSparkline(upSeries: [Double], downSeries: [Double]) -> some View {
        Canvas { ctx, size in
            let w = size.width
            let h = size.height
            guard w > 4, h > 4 else { return }
            let count = min(upSeries.count, downSeries.count)
            let peak = max(1.0, max(upSeries.max() ?? 0, downSeries.max() ?? 0))
            let hasSignal = (upSeries.max() ?? 0) > 0 || (downSeries.max() ?? 0) > 0
            guard count >= 2 else {
                var base = Path()
                base.move(to: CGPoint(x: 0, y: h - 2))
                base.addLine(to: CGPoint(x: w, y: h - 2))
                ctx.stroke(base, with: .color(Color.secondary.opacity(0.25)), lineWidth: 1)
                return
            }

            func strokeSmooth(_ vals: [Double], tint: Color) {
                let stepX = w / CGFloat(count - 1)
                let usableH = max(2, h - 3.5)
                var pts: [CGPoint] = []
                pts.reserveCapacity(count)
                for i in 0..<count {
                    let norm = hasSignal ? CGFloat(max(0, vals[i]) / peak) : 0
                    pts.append(CGPoint(x: CGFloat(i) * stepX, y: h - 1.5 - norm * usableH))
                }
                var p = Path()
                p.move(to: pts[0])
                for i in 1..<pts.count {
                    let prev = pts[i - 1]
                    let cur = pts[i]
                    let midX = (prev.x + cur.x) * 0.5
                    p.addCurve(to: cur, control1: CGPoint(x: midX, y: prev.y), control2: CGPoint(x: midX, y: cur.y))
                }
                ctx.stroke(p, with: .color(tint), style: StrokeStyle(lineWidth: 1.35, lineCap: .round, lineJoin: .round))
            }

            strokeSmooth(downSeries, tint: DS.Colors.download.opacity(0.85))
            strokeSmooth(upSeries, tint: DS.Colors.upload)
        }
        .allowsHitTesting(false)
    }

    private func miniSparkline(series: [Double], accent: Color) -> some View {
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
            let usableH = max(2, h - 3.5)
            var pts: [CGPoint] = []
            pts.reserveCapacity(count)
            for i in 0..<count {
                let norm = hasSignal ? CGFloat(vals[i] / peak) : 0
                let y = h - 1.5 - norm * usableH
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
                    Gradient(colors: [accent.opacity(0.24), accent.opacity(0.01)]),
                    startPoint: CGPoint(x: 0, y: 0),
                    endPoint: CGPoint(x: 0, y: h)
                )
            )
            ctx.stroke(linePath, with: .color(accent), style: StrokeStyle(lineWidth: 1.4, lineCap: .round, lineJoin: .round))
        }
        .allowsHitTesting(false)
    }

    // MARK: - 3. 全宽实时与历史多跨度趋势图

    private var realtimeChartCard: some View {
        OverviewRealtimeTrendCard(
            live: appState.live,
            chartStyle: $appState.settings.chartStyle,
            realtimeScope: $appState.settings.rateScope,
            trendWindow: $trendWindow,
            historicalPoints: historicalTrendPoints,
            initialHoveredRatePoint: initialHoveredRatePoint,
            onSelectHistoricalSlot: { pt in
                triggerTrendSlotDrilldown(pt)
            }
        )
    }

    // MARK: - 4. 底部两栏：左 今日 24h 分布 + 右 今日流量构成（可切换上传/下载）

    private var bottomChartsRow: some View {
        HStack(alignment: .top, spacing: DS.Space.md) {
            hourlyBarCard
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            trafficCompositionCard
                .frame(width: appState.dashboardWindowWidth < 1080 ? 334 : 362)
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
                    let hourCount = max(1, appState.todayHourlyPoints.count)
                    let tickIndices = [0, 4, 8, 12, 16, 20].filter { $0 < hourCount }
                    Chart {
                        ForEach(Array(appState.todayHourlyPoints.enumerated()), id: \.element.id) { idx, pt in
                            BarMark(
                                x: .value("小时", idx),
                                y: .value("字节", Double(pt.bucket.wanUp)),
                                width: .fixed(6)
                            )
                            .foregroundStyle(DS.Colors.uploadGradient)
                            .position(by: .value("方向", "公网上传"))
                            .cornerRadius(3)

                            BarMark(
                                x: .value("小时", idx),
                                y: .value("字节", Double(pt.bucket.wanDown)),
                                width: .fixed(6)
                            )
                            .foregroundStyle(DS.Colors.downloadChartGradient)
                            .position(by: .value("方向", "公网下载"))
                            .cornerRadius(3)
                        }
                    }
                    .chartXScale(domain: -0.5...(Double(hourCount) - 0.5))
                    .chartXAxis {
                        AxisMarks(values: tickIndices) { value in
                            AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5))
                                .foregroundStyle(DS.Colors.chartGrid)
                            AxisValueLabel {
                                if let idx = value.as(Int.self), idx >= 0 && idx < appState.todayHourlyPoints.count {
                                    let prefixStr = String(appState.todayHourlyPoints[idx].hourLabel.prefix(2))
                                    Text(verbatim: "\(prefixStr)时")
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
                        OverviewHourlyHoverOverlay(
                            points: appState.todayHourlyPoints,
                            proxy: proxy,
                            initialHoveredHour: initialHoveredHour,
                            onSelectHour: { triggerHourDrilldown($0) }
                        )
                    }
                    .frame(maxHeight: .infinity)
                    .frame(minHeight: 215)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    private var trafficCompositionCard: some View {
        let t = appState.todayBucket
        let isUp = compositionDirection == .upload
        let slices = compositionSlices
        let sliceSum = slices.reduce(UInt64(0)) { $0 &+ $1.bytes }
        let rawTotal = isUp ? t.totalUp : t.totalDown
        let wanPart = isUp ? t.wanUp : t.wanDown
        let denom = max(rawTotal, sliceSum)
        let nonZeroSlices = slices.filter { $0.bytes > 0 }
        let primaryAccent = isUp ? DS.Colors.upload : DS.Colors.download

        let catEntries: [(category: AppCategory, bytes: UInt64)] = isUp
            ? Array(appState.todayCategoryBreakdown.prefix(4)).map { ($0.category, $0.wanUp) }
            : Array(appState.todayCategoryDownBreakdown.prefix(4)).map { ($0.category, $0.wanDown) }
        let maxCat = max(1, catEntries.first?.bytes ?? 1)

        return DSCard(padding: DS.Space.md) {
            VStack(alignment: .leading, spacing: DS.Space.sm) {
                HStack(spacing: 5) {
                    Text(isUp ? "今日上传构成" : "今日下载构成")
                        .font(DS.Typography.sectionTitle)
                        .lineLimit(1)
                    DSInfoTipIcon(
                        text: "可切换查看上传或下载构成：局域网传输（如 NAS 共享、隔空投送）不计入宽带账单；系统与未归类包含未运行期间的网卡差额及底层协议开销。",
                        id: "ov_comp_tip"
                    )
                    Spacer()
                    DSSegmentedControl(
                        selection: $compositionDirection,
                        options: [
                            DSSegmentedOption(.upload, "上传"),
                            DSSegmentedOption(.download, "下载")
                        ],
                        height: 23,
                        fontSize: 10.5,
                        horizontalPadding: 7
                    )
                }
                .frame(height: 24)

                HStack {
                    Text(verbatim: isUp ? "接口总上传 ↑ \(Fmt.bytes(denom))" : "接口总下载 ↓ \(Fmt.bytes(denom))")
                        .font(DS.Typography.monoCaption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                    Spacer()
                }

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
                            let wanPct = denom > 0 ? (Double(wanPart) / Double(denom) * 100.0) : 0
                            Text(String(format: "%.0f%%", wanPct))
                                .font(.system(size: 13, weight: .bold, design: .rounded))
                                .monospacedDigit()
                                .foregroundStyle(primaryAccent)
                        }
                    }
                    .frame(width: 84, height: 84)

                    VStack(spacing: 6) {
                        ForEach(slices) { s in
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

                // 下半部：A5 公网上传/下载按分类条形图
                HStack {
                    Text(isUp ? "上传应用分类" : "下载应用分类")
                        .font(.system(size: 12, weight: .semibold))
                    Spacer()
                    Button("全部应用 ›") {
                        appState.selectedDashboardSection = .apps
                    }
                    .buttonStyle(.plain)
                    .dsPointingHand()
                    .font(DS.Typography.secondaryMedium)
                    .foregroundStyle(DS.Colors.download)
                }

                if catEntries.isEmpty {
                    Text(isUp ? "今日暂无上传分类数据" : "今日暂无下载分类数据")
                        .font(DS.Typography.secondary)
                        .foregroundStyle(.tertiary)
                        .padding(.vertical, DS.Space.xs)
                } else {
                    VStack(spacing: 6) {
                        ForEach(catEntries, id: \.category) { item in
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
                                    Text(verbatim: Fmt.bytes(item.bytes))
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
                                            .frame(width: max(5, geo.size.width * (Double(item.bytes) / Double(maxCat))))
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
        openTimeMachineDrilldown(
            slotId: "ov_hr_\(hTs)",
            title: slotTitle,
            subtitle: "该时段内的主要公网应用与访问去向",
            from: hTs,
            to: hEnd,
            seedBucket: point.bucket
        )
    }

    private func triggerTrendSlotDrilldown(_ pt: OverviewTrendPoint) {
        guard pt.endTs - pt.slotTs >= 3600 else { return }
        openTimeMachineDrilldown(
            slotId: "ov_tr_\(pt.slotTs)",
            title: "\(pt.tooltipTitle) 流量明细",
            subtitle: "所选趋势时段内的主要公网应用与访问去向",
            from: pt.slotTs,
            to: pt.endTs,
            seedBucket: pt.bucket
        )
    }

    private func openTimeMachineDrilldown(
        slotId: String,
        title: String,
        subtitle: String,
        from startTs: Int,
        to endTs: Int,
        seedBucket: TrafficBucket
    ) {
        selectedHourTs = startTs
        isLoadingDrilldown = true

        if drilldownSnapshot == nil {
            drilldownSnapshot = Database.TimeMachineDrilldownSnapshot(
                id: slotId,
                title: title,
                subtitle: "正在加载该时段的应用与访问去向…",
                bucket: seedBucket,
                topApps: [],
                topDestinations: []
            )
        }

        let loc = appState.locationFilter
        let overrides = appState.settings.appCategoryOverrides
        appState.collector.flushPendingAsync {
            appState.db.queryTimeMachineSlotAsync(
                slotId: slotId,
                title: title,
                subtitle: subtitle,
                from: startTs,
                to: endTs,
                locationFilter: loc,
                categoryOverrides: overrides
            ) { snap in
                withAnimation(DS.Motion.panelTransition) {
                    drilldownSnapshot = snap
                    isLoadingDrilldown = false
                }
            }
        }
    }

    // MARK: - 6. 原生宽带测速 & 负载延迟检测（含隐私保护的公网归属地/运营商/测速节点展示）

    private var speedTestAndDiagnosticsCard: some View {
        OverviewSpeedTestAndDiagCard(
            appState: appState,
            diagnostics: appState.diagnostics,
            ipAudit: appState.ipAudit,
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
    @ObservedObject var diagnostics: NetworkDiagnosticsService
    @ObservedObject var ipAudit: IPPrivacyAuditService
    @ObservedObject var speedTest: SpeedTestService
    @Binding var copiedDiagSnapshot: Bool
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dsBandwidthUnit) private var envUnit
    @Environment(\.dsPalette) private var envPalette

    private var primaryInterfaceInfo: String {
        let det = diagnostics.detail(for: diagnostics.primaryInterfaceKind)
        let name = det.hardwarePortName.isEmpty ? "网络接口" : det.hardwarePortName
        let bsd = det.bsdName.isEmpty ? appState.networkSummary.interfaceName : det.bsdName
        if !det.linkSpeedText.isEmpty {
            return "\(name) (\(bsd) · \(det.linkSpeedText))"
        }
        return bsd.isEmpty || bsd == "—" ? name : "\(name) (\(bsd))"
    }

    /// 隐私安全（不暴露任何公网 IP 字符串）的当前测速出口地区与运营商描述
    private var privacySafeISPAndRegionText: String {
        let bypass = speedTest.bindPhysicalInterface
        if bypass {
            if let dp = ipAudit.directProfile, !dp.country.isEmpty {
                let loc = [dp.country, dp.region, dp.city].filter { !$0.isEmpty }.joined(separator: " ")
                let isp = dp.isp.isEmpty ? dp.org : dp.isp
                return [dp.flagEmoji, loc, isp].filter { !$0.isEmpty }.joined(separator: " · ") + "（物理宽带直连）"
            }
            if let badge = diagnostics.directGeoBadge, !badge.displayText.isEmpty {
                return "\(badge.displayText)（物理宽带直连）"
            }
            if diagnostics.isRefreshingIPs {
                return "正在识别所属地区与运营商…"
            }
            return "本地物理宽带直连（点击测速自动识别运营商）"
        } else {
            let hasProxyTunnel = diagnostics.activeTunnels.contains(where: \.isProxyTunnel) || diagnostics.detectedProxyModeLabel != nil
            if hasProxyTunnel {
                if let gp = ipAudit.globalExitProfile, !gp.country.isEmpty {
                    let loc = [gp.country, gp.city].filter { !$0.isEmpty }.joined(separator: " ")
                    let org = gp.isp.isEmpty ? gp.org : gp.isp
                    return [gp.flagEmoji, loc, org].filter { !$0.isEmpty }.joined(separator: " · ") + "（经代理出口）"
                }
                if let pBadge = diagnostics.proxyGeoBadge, !pBadge.displayText.isEmpty {
                    return "\(pBadge.displayText)（经代理出口）"
                }
            }
            if let badge = diagnostics.directGeoBadge, !badge.displayText.isEmpty {
                return "\(badge.displayText)（系统默认路由）"
            }
            return "系统默认路由（不含公网 IP）"
        }
    }

    private var speedServerLabel: String {
        if let res = speedTest.latestResult {
            return "Apple 全球边缘测速节点 (\(res.testEndpoint))"
        }
        return "Apple 全球边缘测速网 (CDN 就近调度)"
    }

    var body: some View {
        let st = speedTest
        let primaryBSD = diagnostics.detail(for: diagnostics.primaryInterfaceKind).bsdName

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
                        Text("测量当前网络的上下行带宽与满载响应表现，自动隐藏公网 IP 保护隐私")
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
                    .dsPointingHand()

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
                    .dsPointingHand()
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
                        .dsPointingHand()
                        .fixedSize()
                    } else {
                        Button {
                            if diagnostics.directGeoBadge == nil && !diagnostics.isRefreshingIPs {
                                diagnostics.refreshNetworkAndIPs(force: false)
                            }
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
                        .dsPointingHand()
                        .fixedSize()
                    }
                }

                // 隐私安全的网络环境与测速节点信息条（仅显示接口、地区、运营商与测速服务节点，绝不暴露公网 IP）
                HStack(spacing: DS.Space.sm) {
                    contextBadge(icon: "cable.connector.horizontal", label: "物理接口", value: primaryInterfaceInfo)
                    contextBadge(icon: "building.2.crop.circle", label: "地区与运营商", value: privacySafeISPAndRegionText)
                    contextBadge(icon: "server.rack", label: "测速节点", value: speedServerLabel)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))

                if st.isRunning {
                    VStack(alignment: .leading, spacing: 5) {
                        ProgressView(value: st.progressFraction)
                            .tint(DS.Colors.download)
                        Text(verbatim: st.bindPhysicalInterface && !primaryBSD.isEmpty
                             ? "正在通过物理接口 \(primaryBSD) 连接就近边缘节点测量上下行带宽与满载延迟（约 12 秒）…"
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
                    let dlFmt = Fmt.primaryAndSecondaryRate(res.downloadBytesPerSec, unit: envUnit)
                    let ulFmt = Fmt.primaryAndSecondaryRate(res.uploadBytesPerSec, unit: envUnit)
                    let _ = envPalette
                    Divider().opacity(0.55)
                    HStack(spacing: DS.Space.md) {
                        speedMetricBlock(
                            title: "下载带宽",
                            value: dlFmt.primary,
                            sub: dlFmt.secondary,
                            tint: DS.Colors.download
                        )
                        Divider().frame(height: 36)
                        speedMetricBlock(
                            title: "上传带宽",
                            value: ulFmt.primary,
                            sub: ulFmt.secondary,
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
        .onAppear {
            if !appState.isHotspotActive && diagnostics.directGeoBadge == nil && !diagnostics.isRefreshingIPs {
                diagnostics.refreshNetworkAndIPs(force: false)
            }
        }
    }

    private func contextBadge(icon: String, label: String, value: String) -> some View {
        HStack(spacing: 4.5) {
            Image(systemName: icon)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.secondary)
            Text(verbatim: "\(label)：")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.tertiary)
            Text(verbatim: value)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.primary.opacity(0.88))
                .lineLimit(1)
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
    @Binding var trendWindow: OverviewTrendWindow
    let historicalPoints: [OverviewTrendPoint]
    let onSelectHistoricalSlot: (OverviewTrendPoint) -> Void
    @Environment(\.dsBandwidthUnit) private var envUnit
    @Environment(\.dsPalette) private var envPalette
    private let initialHoveredRatePoint: RatePoint?

    init(
        live: LiveRateState,
        chartStyle: Binding<PopoverChartStyle>,
        realtimeScope: Binding<RateScopeMode>,
        trendWindow: Binding<OverviewTrendWindow>,
        historicalPoints: [OverviewTrendPoint],
        initialHoveredRatePoint: RatePoint? = nil,
        onSelectHistoricalSlot: @escaping (OverviewTrendPoint) -> Void
    ) {
        self.live = live
        self._chartStyle = chartStyle
        self._realtimeScope = realtimeScope
        self._trendWindow = trendWindow
        self.historicalPoints = historicalPoints
        self.initialHoveredRatePoint = initialHoveredRatePoint
        self.onSelectHistoricalSlot = onSelectHistoricalSlot
    }

    private var rawRealtimePoints: [RatePoint] {
        let cutoff = Date().addingTimeInterval(TimeInterval(-trendWindow.liveMinutes * 60 - 15))
        let raw = Fmt.sliceRateHistory(live.rateHistory, since: cutoff)
        return raw.isEmpty ? live.rateHistory : raw
    }

    private var curveRealtimeSeries: (points: [RatePoint], domain: ClosedRange<Date>) {
        let pts = rawRealtimePoints
        let windowSec = Double(trendWindow.liveMinutes * 60)
        let slotDt = windowSec / 60.0
        let latestTs = pts.last?.date.timeIntervalSince1970 ?? Date().timeIntervalSince1970

        if slotDt < 2.0 {
            let endDate = Date(timeIntervalSince1970: latestTs)
            let startDate = endDate.addingTimeInterval(-windowSec)
            return (pts.filter { $0.date >= startDate }, startDate...endDate)
        }

        let completedEndTs = floor(latestTs / slotDt) * slotDt
        let firstTs = pts.first?.date.timeIntervalSince1970 ?? latestTs
        let endTs = firstTs < completedEndTs ? completedEndTs : (completedEndTs + slotDt)
        let startTs = endTs - windowSec

        var bucketed: [RatePoint] = []
        bucketed.reserveCapacity(60)
        var cursor = 0
        for i in 0..<60 {
            let bStart = startTs + Double(i) * slotDt
            let bEnd = bStart + slotDt
            while cursor < pts.count && pts[cursor].date.timeIntervalSince1970 < bStart {
                cursor += 1
            }
            var sumTotalUp = 0.0
            var sumTotalDown = 0.0
            var sumWanUp = 0.0
            var sumWanDown = 0.0
            var sumLanUp = 0.0
            var sumLanDown = 0.0
            var hits = 0
            var scan = cursor
            while scan < pts.count && pts[scan].date.timeIntervalSince1970 < bEnd {
                let p = pts[scan]
                sumTotalUp += p.totalUpRate
                sumTotalDown += p.totalDownRate
                sumWanUp += p.wanUpRate
                sumWanDown += p.wanDownRate
                sumLanUp += p.lanUpRate
                sumLanDown += p.lanDownRate
                hits += 1
                scan += 1
            }
            cursor = scan
            let inv = hits > 0 ? (1.0 / Double(hits)) : 0
            let bDate = Date(timeIntervalSince1970: bStart)
            bucketed.append(RatePoint(
                timestampMs: Int(bStart * 1000),
                date: bDate,
                totalUpRate: sumTotalUp * inv,
                totalDownRate: sumTotalDown * inv,
                wanUpRate: sumWanUp * inv,
                wanDownRate: sumWanDown * inv,
                lanUpRate: sumLanUp * inv,
                lanDownRate: sumLanDown * inv
            ))
        }
        return (bucketed, Date(timeIntervalSince1970: startTs)...Date(timeIntervalSince1970: endTs - slotDt))
    }

    private var historicalTotals: (up: UInt64, down: UInt64) {
        var u: UInt64 = 0
        var d: UInt64 = 0
        for pt in historicalPoints {
            if realtimeScope == .wanOnly {
                u &+= pt.bucket.wanUp
                d &+= pt.bucket.wanDown
            } else {
                u &+= max(pt.bucket.totalUp, pt.bucket.wanUp &+ pt.bucket.lanUp)
                d &+= max(pt.bucket.totalDown, pt.bucket.wanDown &+ pt.bucket.lanDown)
            }
        }
        return (u, d)
    }

    var body: some View {
        let _ = envPalette
        let isLive = trendWindow.isLiveRateWindow
        let curUp = realtimeScope == .wanOnly ? live.wanUpRate : live.totalUpRate
        let curDown = realtimeScope == .wanOnly ? live.wanDownRate : live.totalDownRate
        let upFmt = Fmt.primaryAndSecondaryRate(curUp, unit: envUnit)
        let downFmt = Fmt.primaryAndSecondaryRate(curDown, unit: envUnit)
        let isMirrored = chartStyle == .centeredBars
        let rawPoints = rawRealtimePoints

        DSCard(padding: DS.Space.md) {
            VStack(alignment: .leading, spacing: DS.Space.sm) {
                HStack(alignment: .center, spacing: DS.Space.xs) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(isLive ? "实时速率趋势" : "流量趋势（近 \(trendWindow.rawValue)）")
                            .font(DS.Typography.sectionTitle)
                            .lineLimit(1)
                            .fixedSize()
                        if isLive {
                            HStack(spacing: DS.Space.sm) {
                                HStack(spacing: 4) {
                                    Circle().fill(DS.Colors.upload).frame(width: 6.5, height: 6.5)
                                    Text(verbatim: "上传 \(upFmt.primary) (\(upFmt.secondary))")
                                        .font(DS.Typography.monoSmall)
                                        .monospacedDigit()
                                        .lineLimit(1)
                                        .minimumScaleFactor(0.9)
                                        .foregroundStyle(DS.Colors.upload)
                                        .frame(width: 170, alignment: .leading)
                                }
                                HStack(spacing: 4) {
                                    Circle().fill(DS.Colors.download).frame(width: 6.5, height: 6.5)
                                    Text(verbatim: "下载 \(downFmt.primary) (\(downFmt.secondary))")
                                        .font(DS.Typography.monoSmall)
                                        .monospacedDigit()
                                        .lineLimit(1)
                                        .minimumScaleFactor(0.9)
                                        .foregroundStyle(DS.Colors.download)
                                        .frame(width: 170, alignment: .leading)
                                }
                            }
                        } else {
                            let sums = historicalTotals
                            HStack(spacing: DS.Space.md) {
                                HStack(spacing: 4) {
                                    Circle().fill(DS.Colors.upload).frame(width: 6.5, height: 6.5)
                                    Text(verbatim: "区间上传 \(Fmt.bytes(sums.up))")
                                        .font(DS.Typography.monoSmall)
                                        .monospacedDigit()
                                        .foregroundStyle(DS.Colors.upload)
                                }
                                HStack(spacing: 4) {
                                    Circle().fill(DS.Colors.download).frame(width: 6.5, height: 6.5)
                                    Text(verbatim: "区间下载 \(Fmt.bytes(sums.down))")
                                        .font(DS.Typography.monoSmall)
                                        .monospacedDigit()
                                        .foregroundStyle(DS.Colors.download)
                                }
                            }
                        }
                    }

                    Spacer(minLength: DS.Space.xxs)

                    HStack(spacing: 6) {
                        DSSegmentedControl(
                            selection: $chartStyle,
                            options: [
                                DSSegmentedOption(.centeredBars, isLive ? "频谱" : "柱状"),
                                DSSegmentedOption(.smoothArea, "曲线")
                            ],
                            height: 24,
                            fontSize: 10.5,
                            horizontalPadding: 7
                        )

                        DSSegmentedControl(
                            selection: $realtimeScope,
                            options: [
                                DSSegmentedOption(.wanOnly, "公网"),
                                DSSegmentedOption(.totalInterface, "全部")
                            ],
                            height: 24,
                            fontSize: 10.5,
                            horizontalPadding: 7
                        )

                        DSSegmentedControl(
                            selection: $trendWindow,
                            options: OverviewTrendWindow.allCases.map {
                                DSSegmentedOption($0, $0.rawValue)
                            },
                            height: 24,
                            fontSize: 10.5,
                            horizontalPadding: 6
                        )
                    }
                }
                .frame(height: 38)

                if isLive {
                    if isMirrored {
                        DSCenteredMirroredRateChart(
                            points: rawPoints,
                            windowSeconds: TimeInterval(trendWindow.liveMinutes * 60),
                            scope: realtimeScope,
                            axisSide: .leading,
                            showBottomTimeAxis: true,
                            externalHoveredPoint: initialHoveredRatePoint
                        )
                        .frame(height: 156)
                    } else {
                        let curve = curveRealtimeSeries
                        Chart {
                            ForEach(curve.points) { pt in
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
                        }
                        .chartXScale(domain: curve.domain)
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
                                        Text(verbatim: Fmt.menuRate(max(0, v), unit: envUnit))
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
                            RealtimeSmoothHoverOverlay(
                                points: curve.points,
                                realtimeScope: realtimeScope,
                                unit: envUnit,
                                proxy: proxy,
                                initialHoveredPoint: initialHoveredRatePoint
                            )
                        }
                        .frame(height: 156)
                    }
                } else {
                    OverviewHistoricalWindowChart(
                        points: historicalPoints,
                        chartStyle: chartStyle,
                        scope: realtimeScope,
                        onSelectSlot: onSelectHistoricalSlot
                    )
                    .frame(height: 156)
                }
            }
        }
    }
}

private struct OverviewHistoricalWindowChart: View {
    let points: [OverviewTrendPoint]
    let chartStyle: PopoverChartStyle
    let scope: RateScopeMode
    let onSelectSlot: (OverviewTrendPoint) -> Void
    @State private var hoveredIdx: Int? = nil

    private func metricValues(for pt: OverviewTrendPoint) -> (up: Double, down: Double) {
        if scope == .wanOnly {
            return (Double(pt.bucket.wanUp), Double(pt.bucket.wanDown))
        }
        let u = max(pt.bucket.totalUp, pt.bucket.wanUp &+ pt.bucket.lanUp)
        let d = max(pt.bucket.totalDown, pt.bucket.wanDown &+ pt.bucket.lanDown)
        return (Double(u), Double(d))
    }

    var body: some View {
        let count = max(1, points.count)
        let step = max(1, count / 6)
        let tickIndices = Array(stride(from: 0, to: count, by: step))
        let barW: CGFloat = count > 40 ? 4.5 : (count > 24 ? 6.5 : 8.5)

        Chart {
            ForEach(Array(points.enumerated()), id: \.element.id) { idx, pt in
                let m = metricValues(for: pt)
                if chartStyle == .centeredBars {
                    BarMark(
                        x: .value("时段", idx),
                        y: .value("流量", m.up),
                        width: .fixed(barW)
                    )
                    .foregroundStyle(DS.Colors.uploadGradient)
                    .position(by: .value("方向", "上传"))
                    .cornerRadius(2.5)

                    BarMark(
                        x: .value("时段", idx),
                        y: .value("流量", m.down),
                        width: .fixed(barW)
                    )
                    .foregroundStyle(DS.Colors.downloadChartGradient)
                    .position(by: .value("方向", "下载"))
                    .cornerRadius(2.5)
                } else {
                    AreaMark(
                        x: .value("时段", idx),
                        y: .value("流量", m.down),
                        series: .value("方向", "下载")
                    )
                    .interpolationMethod(.monotone)
                    .foregroundStyle(DS.Colors.downloadAreaGradient)

                    LineMark(
                        x: .value("时段", idx),
                        y: .value("流量", m.down),
                        series: .value("方向", "下载")
                    )
                    .interpolationMethod(.monotone)
                    .lineStyle(StrokeStyle(lineWidth: 1.8))
                    .foregroundStyle(DS.Colors.download)

                    AreaMark(
                        x: .value("时段", idx),
                        y: .value("流量", m.up),
                        series: .value("方向", "上传")
                    )
                    .interpolationMethod(.monotone)
                    .foregroundStyle(DS.Colors.uploadAreaGradient)

                    LineMark(
                        x: .value("时段", idx),
                        y: .value("流量", m.up),
                        series: .value("方向", "上传")
                    )
                    .interpolationMethod(.monotone)
                    .lineStyle(StrokeStyle(lineWidth: 1.8))
                    .foregroundStyle(DS.Colors.upload)
                }
            }
        }
        .chartXScale(domain: -0.5...(Double(count) - 0.5))
        .chartYScale(domain: .automatic(includesZero: true))
        .chartXAxis {
            AxisMarks(values: tickIndices) { value in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5))
                    .foregroundStyle(DS.Colors.chartGrid)
                AxisValueLabel {
                    if let idx = value.as(Int.self), idx >= 0 && idx < points.count {
                        Text(verbatim: points[idx].label)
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
                        Text(verbatim: Fmt.bytes(max(0, v)))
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
                        .dsPointingHand(!points.isEmpty && (points.first.map { $0.endTs - $0.slotTs >= 3600 } ?? false))
                        .onContinuousHover { phase in
                            if DSScrollActivityMonitor.shared.isLiveScrolling {
                                if hoveredIdx != nil { hoveredIdx = nil }
                                return
                            }
                            switch phase {
                            case .active(let loc):
                                if let plotFrame = proxy.plotFrame {
                                    let plotRect = geo[plotFrame]
                                    let x = loc.x - plotRect.origin.x
                                    if x >= -4 && x <= plotRect.width + 4,
                                       let rawIdx: Double = proxy.value(atX: min(max(0, x), plotRect.width)),
                                       !points.isEmpty {
                                        let next = min(points.count - 1, max(0, Int(round(rawIdx))))
                                        if hoveredIdx != next { hoveredIdx = next }
                                    } else if hoveredIdx != nil {
                                        hoveredIdx = nil
                                    }
                                }
                            case .ended:
                                if hoveredIdx != nil { hoveredIdx = nil }
                            }
                        }
                        .onTapGesture {
                            if let idx = hoveredIdx, idx >= 0, idx < points.count {
                                onSelectSlot(points[idx])
                            }
                        }

                    if let idx = hoveredIdx, idx >= 0, idx < points.count, let plotFrame = proxy.plotFrame {
                        let pt = points[idx]
                        let m = metricValues(for: pt)
                        let plotRect = geo[plotFrame]
                        let anchorX = proxy.position(forX: idx) ?? (plotRect.width / 2)
                        DSPlotFloatingTooltip(
                            plotRect: plotRect,
                            anchorX: anchorX,
                            chipWidth: DSChartTooltipChip.Style.regular.totalWidth,
                            chipHeight: DSChartTooltipChip.Style.regular.height
                        ) {
                            DSChartTooltipChip(
                                title: pt.tooltipTitle,
                                uploadText: Fmt.bytes(m.up),
                                downloadText: Fmt.bytes(m.down),
                                style: .regular
                            )
                        }
                    }
                }
            }
        }
    }
}

private struct OverviewHourlyHoverOverlay: View {
    let points: [HourlyTrafficPoint]
    let proxy: ChartProxy
    let onSelectHour: (HourlyTrafficPoint) -> Void
    @State private var hoveredHour: HourlyTrafficPoint?

    init(
        points: [HourlyTrafficPoint],
        proxy: ChartProxy,
        initialHoveredHour: HourlyTrafficPoint?,
        onSelectHour: @escaping (HourlyTrafficPoint) -> Void
    ) {
        self.points = points
        self.proxy = proxy
        self.onSelectHour = onSelectHour
        self._hoveredHour = State(initialValue: initialHoveredHour)
    }

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .topLeading) {
                Rectangle()
                    .fill(Color.clear)
                    .contentShape(Rectangle())
                    .dsPointingHand()
                    .onContinuousHover { phase in
                        if DSScrollActivityMonitor.shared.isLiveScrolling {
                            if hoveredHour != nil { hoveredHour = nil }
                            return
                        }
                        switch phase {
                        case .active(let loc):
                            if let plotFrame = proxy.plotFrame {
                                let plotRect = geo[plotFrame]
                                let x = loc.x - plotRect.origin.x
                                if x >= -4 && x <= plotRect.width + 4,
                                   let hVal: Double = proxy.value(atX: min(max(0, x), plotRect.width)),
                                   !points.isEmpty {
                                    let idx = min(points.count - 1, max(0, Int(round(hVal))))
                                    let nextH = points[idx]
                                    if hoveredHour?.id != nextH.id {
                                        hoveredHour = nextH
                                    }
                                } else if hoveredHour != nil {
                                    hoveredHour = nil
                                }
                            }
                        case .ended:
                            if hoveredHour != nil { hoveredHour = nil }
                        }
                    }
                    .onTapGesture {
                        if let h = hoveredHour {
                            onSelectHour(h)
                        }
                    }

                if let h = hoveredHour,
                   let hIdx = points.firstIndex(where: { $0.id == h.id }),
                   let plotFrame = proxy.plotFrame {
                    let plotRect = geo[plotFrame]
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
}

private struct RealtimeSmoothHoverOverlay: View {
    let points: [RatePoint]
    let realtimeScope: RateScopeMode
    let unit: BandwidthUnitFormat
    let proxy: ChartProxy
    @State private var hoveredRatePoint: RatePoint?

    init(
        points: [RatePoint],
        realtimeScope: RateScopeMode,
        unit: BandwidthUnitFormat,
        proxy: ChartProxy,
        initialHoveredPoint: RatePoint?
    ) {
        self.points = points
        self.realtimeScope = realtimeScope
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
                        if DSScrollActivityMonitor.shared.isLiveScrolling {
                            if hoveredRatePoint != nil { hoveredRatePoint = nil }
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
                            if hoveredRatePoint != nil { hoveredRatePoint = nil }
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
