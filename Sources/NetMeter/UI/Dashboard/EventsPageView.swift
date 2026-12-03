import Charts
import SwiftUI

/// A2 上传事件时间线页面：按天分组展示持续突发上传事件卡片，点击查看迷你速率曲线、应用构成与主要目的地
struct EventsPageView: View {
    @ObservedObject var appState: AppState
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dsBandwidthUnit) private var dsBandwidthUnit

    @State private var onlyIdleEvents: Bool = false
    @State private var dbEvents: [UploadEventRecord]
    @State private var selectedEventID: Int64? = nil
    @State private var showInspector: Bool
    @State private var userToggledInspector: Bool = false
    @State private var isLoading: Bool
    @State private var hoveredSampleIndex: Int?
    private let hasInitialHoverInjection: Bool

    init(
        appState: AppState,
        initialEvents: [UploadEventRecord] = [],
        initialHoveredSampleIndex: Int? = nil
    ) {
        self.appState = appState
        self.hasInitialHoverInjection = initialHoveredSampleIndex != nil
        _showInspector = State(initialValue: appState.dashboardWindowWidth >= 1100 || initialHoveredSampleIndex != nil)
        _isLoading = State(initialValue: initialEvents.isEmpty && appState.ongoingEvent == nil)
        _dbEvents = State(initialValue: initialEvents)
        _hoveredSampleIndex = State(initialValue: initialHoveredSampleIndex)
    }

    private func displayDestKey(_ rawKey: String) -> String {
        let clean = DestinationAnalyzer.cleanDisplayKey(rawKey)
        return Fmt.maskIP(clean, masked: appState.settings.maskPublicIPs)
    }

    private var activeRangeTimestamps: (start: Int, end: Int) {
        let now = Date()
        let cal = Calendar.current
        switch appState.sharedTimeRange {
        case .today:
            return (TimeBucket.startOfDay(now), TimeBucket.endOfDay(now))
        case .yesterday:
            let y = cal.date(byAdding: .day, value: -1, to: now) ?? now
            return (TimeBucket.startOfDay(y), TimeBucket.endOfDay(y))
        case .last7Days:
            let s = cal.date(byAdding: .day, value: -6, to: cal.startOfDay(for: now)) ?? now
            return (TimeBucket.startOfDay(s), TimeBucket.endOfDay(now))
        case .last30Days:
            let s = cal.date(byAdding: .day, value: -29, to: cal.startOfDay(for: now)) ?? now
            return (TimeBucket.startOfDay(s), TimeBucket.endOfDay(now))
        case .billingCycle:
            let cyc = TimeBucket.billingCycleRange(now: now, startDay: appState.settings.billingStartDay)
            return (Int(cyc.start.timeIntervalSince1970), Int(cyc.end.timeIntervalSince1970))
        case .custom:
            let s = min(appState.sharedCustomStart, appState.sharedCustomEnd)
            let e = max(appState.sharedCustomStart, appState.sharedCustomEnd)
            return (TimeBucket.startOfDay(s), TimeBucket.endOfDay(e))
        }
    }

    private var mergedEvents: [UploadEventRecord] {
        var list = dbEvents
        let range = activeRangeTimestamps
        if let ongoing = appState.ongoingEvent,
           appState.isLocationIncluded(ongoing.locationId),
           ongoing.endTs >= range.start && ongoing.startTs < range.end {
            if let idx = list.firstIndex(where: { $0.id == ongoing.id && ongoing.id > 0 }) {
                list[idx] = ongoing
            } else {
                list.insert(ongoing, at: 0)
            }
        }
        let q = appState.sharedSearchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return list.filter { ev in
            if onlyIdleEvents && !ev.wasIdle { return false }
            if !q.isEmpty {
                let appHit = ev.topApps.contains { $0.displayName.lowercased().contains(q) || $0.process.lowercased().contains(q) }
                let destHit = ev.topDestinations.contains { $0.destKey.lowercased().contains(q) || $0.serviceName.lowercased().contains(q) }
                if !appHit && !destHit { return false }
            }
            return true
        }
        .sorted { $0.startTs > $1.startTs }
    }

    private var groupedByDay: [(dayKey: String, dayLabel: String, events: [UploadEventRecord])] {
        var dict: [String: [UploadEventRecord]] = [:]
        for ev in mergedEvents {
            let k = Fmt.dayKeyFormatter.string(from: ev.startDate)
            dict[k, default: []].append(ev)
        }
        let todayKey = Fmt.dayKeyFormatter.string(from: Date())
        let yKey = Fmt.dayKeyFormatter.string(from: Calendar.current.date(byAdding: .day, value: -1, to: Date()) ?? Date())

        return dict.keys.sorted(by: >).map { k in
            let label: String
            if k == todayKey { label = "今天 · \(k)" }
            else if k == yKey { label = "昨天 · \(k)" }
            else { label = k }
            return (k, label, dict[k] ?? [])
        }
    }

    private var selectedEvent: UploadEventRecord? {
        guard let id = selectedEventID else { return mergedEvents.first }
        return mergedEvents.first(where: { $0.id == id }) ?? mergedEvents.first
    }

    var body: some View {
        DSInspectorSplitView(isPresented: $showInspector, inspectorWidth: 266) {
            VStack(spacing: 0) {
                topConditionBar
                if appState.sharedTimeRange == .custom {
                    Divider().opacity(0.5)
                    customDateSubbar
                }
                Divider()

                if isLoading && mergedEvents.isEmpty {
                    VStack(spacing: DS.Space.sm) {
                        ForEach(0..<4, id: \.self) { _ in
                            DSSkeletonBar(height: 64)
                        }
                    }
                    .padding(DS.Space.lg)
                    .frame(maxHeight: .infinity, alignment: .top)
                } else if mergedEvents.isEmpty {
                    DSEmptyStateView(
                        symbol: "bolt.horizontal.circle",
                        title: "暂无持续高上传事件",
                        message: String(
                            format: "当公网上传速率连续 ≥ %.1f Mbps 且持续满 %d 秒时，将自动记录起止时间、主要应用与访问去向。",
                            appState.settings.eventThresholdMbps,
                            appState.settings.eventMinDurationSeconds
                        ),
                        actionTitle: "调整记录阈值…",
                        action: {
                            appState.selectedDashboardSection = .settings
                        }
                    )
                    .frame(maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: DS.Space.lg) {
                            ForEach(groupedByDay, id: \.dayKey) { group in
                                VStack(alignment: .leading, spacing: DS.Space.sm) {
                                    HStack(spacing: DS.Space.xs) {
                                        Circle()
                                            .fill(DS.Colors.upload)
                                            .frame(width: 7, height: 7)
                                        Text(verbatim: group.dayLabel)
                                            .font(DS.Typography.sectionTitle)
                                        Text(verbatim: "\(group.events.count) 次")
                                            .font(DS.Typography.secondary)
                                            .monospacedDigit()
                                            .foregroundStyle(.secondary)
                                        Spacer()
                                    }

                                    ForEach(group.events) { ev in
                                        eventTimelineCard(ev)
                                    }
                                }
                            }
                        }
                        .padding(DS.Space.md)
                    }
                }
            }
        } inspector: {
            eventDetailInspector
                .foregroundStyle(DS.Colors.primaryText(colorScheme))
        }
        .onAppear {
            if !userToggledInspector && !hasInitialHoverInjection {
                showInspector = appState.dashboardWindowWidth >= 1100
            }
            if dbEvents.isEmpty {
                reloadEvents(flushFirst: false)
            } else {
                isLoading = false
            }
        }
        .onChange(of: appState.dashboardWindowWidth) { _, newW in
            if !userToggledInspector && !hasInitialHoverInjection {
                showInspector = newW >= 1100
            }
        }
        .onChange(of: appState.sharedTimeRange) { _, _ in reloadEvents(flushFirst: false) }
        .onChange(of: appState.settings.selectedLocationFilterKey) { _, _ in reloadEvents(flushFirst: false) }
        .onChange(of: appState.sharedCustomStart) { _, _ in if appState.sharedTimeRange == .custom { reloadEvents(flushFirst: false) } }
        .onChange(of: appState.sharedCustomEnd) { _, _ in if appState.sharedTimeRange == .custom { reloadEvents(flushFirst: false) } }
        .onChange(of: appState.todayEventsCount) { _, _ in reloadEvents(flushFirst: false) }
        .onChange(of: appState.ongoingEvent) { _, _ in reloadEvents(flushFirst: false) }
    }

    private var topConditionBar: some View {
        HStack(spacing: DS.Space.sm) {
            HStack(spacing: 6) {
                Image(systemName: "waveform.path.ecg")
                    .foregroundStyle(DS.Colors.upload)
                    .font(.system(size: 12))
                Text(String(format: "触发条件：上传 ≥ %.1f Mbps 且持续 ≥ %d 秒", appState.settings.eventThresholdMbps, appState.settings.eventMinDurationSeconds))
                    .font(DS.Typography.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 4)

            Toggle("仅空闲时段", isOn: $onlyIdleEvents)
                .toggleStyle(.switch)
                .controlSize(.small)
                .font(DS.Typography.secondary)
                .fixedSize()

            Button("调整阈值…") {
                appState.selectedDashboardSection = .settings
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .font(DS.Typography.secondary)
            .fixedSize()
            .dsPointingHand()

            Button {
                userToggledInspector = true
                showInspector.toggle()
            } label: {
                Image(systemName: "sidebar.trailing")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(showInspector ? DS.Colors.download : .secondary)
                    .frame(width: 26, height: 26)
                    .background(
                        RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
                            .fill(showInspector ? DS.Colors.download.opacity(0.14) : DS.Colors.subtleFill(colorScheme))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
                            .strokeBorder(showInspector ? DS.Colors.download.opacity(0.32) : DS.Colors.cardBorder(colorScheme), lineWidth: 0.8)
                    )
            }
            .buttonStyle(.plain)
            .fixedSize()
            .dsPointingHand()
            .accessibilityLabel(showInspector ? "收起事件详情栏" : "展开事件详情栏")
            .dsTooltip(showInspector ? "收起详情栏" : "展开详情栏", id: "events_inspector_toggle", preferredEdge: .bottom)
        }
        .padding(.horizontal, DS.Space.md)
        .frame(height: 40)
    }

    private var customDateSubbar: some View {
        let now = Date()
        let lowerEnd = min(appState.sharedCustomStart, now)
        return HStack(spacing: DS.Space.sm) {
            Image(systemName: "calendar.badge.clock")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            Text("自定义时段")
                .font(DS.Typography.secondaryMedium)
                .foregroundStyle(.secondary)
            DatePicker("从", selection: $appState.sharedCustomStart, in: ...appState.sharedCustomEnd, displayedComponents: .date)
                .datePickerStyle(.compact)
                .font(DS.Typography.secondary)
                .fixedSize()
            DatePicker("至", selection: $appState.sharedCustomEnd, in: lowerEnd...now, displayedComponents: .date)
                .datePickerStyle(.compact)
                .font(DS.Typography.secondary)
                .fixedSize()
            Spacer()
        }
        .padding(.horizontal, DS.Space.md)
        .frame(height: 34)
        .background(DS.Colors.subtleFill(colorScheme).opacity(0.5))
    }

    private func eventTimelineCard(_ ev: UploadEventRecord) -> some View {
        let isSelected = selectedEvent?.id == ev.id
        let startStr = Fmt.timeHMSFormatter.string(from: ev.startDate)
        let endStr = ev.isOngoing ? "进行中" : Fmt.timeHMSFormatter.string(from: ev.endDate)
        let leadApp = ev.topApps.first
        let leadDest = ev.topDestinations.first

        return Button {
            selectedEventID = ev.id
            if !showInspector { showInspector = true }
        } label: {
            DSCard(padding: DS.Space.md, hoverable: true) {
                HStack(alignment: .center, spacing: DS.Space.md) {
                    // 左侧时间与状态
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: DS.Space.xs) {
                            Text(verbatim: "\(startStr) – \(endStr)")
                                .font(.system(size: 13, weight: .semibold, design: .monospaced))
                                .foregroundStyle(.primary)

                            Text(verbatim: Fmt.durationText(ev.durationSeconds))
                                .font(DS.Typography.secondaryMedium)
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(Color.primary.opacity(0.06), in: Capsule())

                            if ev.isOngoing {
                                DSStatusBadge(level: .anomaly, customText: "正在上传")
                            } else if ev.wasIdle {
                                DSStatusBadge(level: .notice, customText: "空闲时段")
                            }
                        }

                        HStack(spacing: DS.Space.sm) {
                            if let leadApp {
                                HStack(spacing: 4) {
                                    Image(nsImage: AppResolver.shared.icon(rawName: leadApp.process, bundleId: leadApp.bundleId, path: leadApp.path))
                                        .resizable()
                                        .frame(width: 15, height: 15)
                                    Text(verbatim: leadApp.displayName + (leadApp.isProxied ? "（经代理）" : ""))
                                        .font(DS.Typography.secondaryMedium)
                                        .foregroundStyle(.primary.opacity(0.88))
                                        .lineLimit(1)
                                }
                            }
                            if let leadDest {
                                HStack(spacing: 4) {
                                    Image(systemName: "arrow.up.right.circle")
                                        .font(.system(size: 10))
                                        .foregroundStyle(.secondary)
                                    Text(verbatim: displayDestKey(leadDest.destKey))
                                        .font(DS.Typography.monoCaption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                        }
                    }

                    Spacer(minLength: DS.Space.xs)

                    // 中间迷你波形预览
                    if ev.rateSeries.count >= 2 {
                        Chart {
                            ForEach(Array(ev.rateSeries.enumerated()), id: \.offset) { idx, val in
                                AreaMark(x: .value("i", idx), y: .value("r", max(0, val)))
                                    .interpolationMethod(.monotone)
                                    .foregroundStyle(DS.Colors.uploadAreaGradient)
                                LineMark(x: .value("i", idx), y: .value("r", max(0, val)))
                                    .interpolationMethod(.monotone)
                                    .lineStyle(StrokeStyle(lineWidth: 1.5))
                                    .foregroundStyle(DS.Colors.upload)
                            }
                        }
                        .chartXAxis(.hidden)
                        .chartYAxis(.hidden)
                        .frame(width: 96, height: 32)
                        .allowsHitTesting(false)
                    }

                    // 右侧累计量与峰值速率（固定最小槽位防左挤迷你波形，速率单位与全局设置一致）
                    VStack(alignment: .trailing, spacing: 2) {
                        DSMetricBytesText(bytes: ev.totalWanUp, size: 19, color: DS.Colors.upload, prefix: "↑")
                        Text(verbatim: "峰值 \(Fmt.menuRate(ev.peakRateBps, unit: dsBandwidthUnit))")
                            .font(DS.Typography.monoCaption)
                            .monospacedDigit()
                            .lineLimit(1)
                            .foregroundStyle(.secondary)
                    }
                    .frame(minWidth: 96, alignment: .trailing)
                }
            }
            .overlay(
                RoundedRectangle(cornerRadius: DS.Radius.card, style: .continuous)
                    .strokeBorder(isSelected ? DS.Colors.upload.opacity(0.75) : Color.clear, lineWidth: 1.5)
            )
        }
        .buttonStyle(.plain)
        .dsPointingHand()
    }

    private var eventDetailInspector: some View {
        ScrollView {
            if let ev = selectedEvent {
                VStack(alignment: .leading, spacing: DS.Space.md) {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("突发事件详情")
                                .font(DS.Typography.sectionTitle)
                            Spacer()
                            if ev.wasIdle {
                                DSStatusBadge(level: .notice, customText: "空闲期间")
                            }
                        }
                        Text(verbatim: "\(Fmt.fullDateTimeFormatter.string(from: ev.startDate)) 起 · 持续 \(Fmt.durationText(ev.durationSeconds))")
                            .font(DS.Typography.secondary)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }

                    HStack(spacing: DS.Space.xs) {
                        DSCard(padding: DS.Space.xs) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("事件总上传")
                                    .font(DS.Typography.secondary)
                                    .foregroundStyle(.secondary)
                                DSMetricBytesText(bytes: ev.totalWanUp, size: 17, color: DS.Colors.upload)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        DSCard(padding: DS.Space.xs) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("峰值速率")
                                    .font(DS.Typography.secondary)
                                    .foregroundStyle(.secondary)
                                DSMetricRateText(bytesPerSec: ev.peakRateBps, size: 16, color: DS.Colors.upload)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }

                    // 迷你速率曲线（支持悬停准线与绘图区内钳制浮动提示，头部恒定高度零重排）
                    VStack(alignment: .leading, spacing: DS.Space.xs) {
                        Text("事件速率曲线")
                            .font(.system(size: 12, weight: .semibold))
                            .lineLimit(1)
                            .frame(height: 18)

                        Chart {
                            ForEach(Array(ev.rateSeries.enumerated()), id: \.offset) { idx, val in
                                AreaMark(x: .value("采样", idx), y: .value("速率", max(0, val)))
                                    .interpolationMethod(.monotone)
                                    .foregroundStyle(DS.Colors.uploadAreaGradient)
                                LineMark(x: .value("采样", idx), y: .value("速率", max(0, val)))
                                    .interpolationMethod(.monotone)
                                    .lineStyle(StrokeStyle(lineWidth: 1.8))
                                    .foregroundStyle(DS.Colors.upload)
                            }
                        }
                        .chartXAxis(.hidden)
                        .chartYAxis {
                            AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) { v in
                                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5, dash: [3, 3]))
                                    .foregroundStyle(DS.Colors.chartGrid)
                                AxisValueLabel {
                                    if let d = v.as(Double.self) {
                                        Text(verbatim: Fmt.menuRate(d, unit: dsBandwidthUnit))
                                            .font(DS.Typography.monoCaption)
                                            .monospacedDigit()
                                            .frame(width: 52, alignment: .trailing)
                                    }
                                }
                            }
                        }
                        .chartOverlay { proxy in
                            GeometryReader { geo in
                                ZStack(alignment: .topLeading) {
                                    Rectangle()
                                        .fill(Color.clear)
                                        .contentShape(Rectangle())
                                        .onContinuousHover { phase in
                                            if DSScrollActivityMonitor.shared.isLiveScrolling {
                                                if hoveredSampleIndex != nil {
                                                    hoveredSampleIndex = nil
                                                }
                                                return
                                            }
                                            switch phase {
                                            case .active(let loc):
                                                var nextIdx: Int? = nil
                                                if let plotFrame = proxy.plotFrame, !ev.rateSeries.isEmpty {
                                                    let plotRect = geo[plotFrame]
                                                    let x = loc.x - plotRect.origin.x
                                                    if x >= -2 && x <= plotRect.width + 2,
                                                       let rawIdx: Double = proxy.value(atX: min(max(0, x), plotRect.width)) {
                                                        nextIdx = min(ev.rateSeries.count - 1, max(0, Int(round(rawIdx))))
                                                    }
                                                }
                                                if hoveredSampleIndex != nextIdx {
                                                    hoveredSampleIndex = nextIdx
                                                }
                                            case .ended:
                                                if hoveredSampleIndex != nil {
                                                    hoveredSampleIndex = nil
                                                }
                                            }
                                        }

                                    if let hi = hoveredSampleIndex, hi >= 0 && hi < ev.rateSeries.count,
                                       let plotFrame = proxy.plotFrame {
                                        let plotRect = geo[plotFrame]
                                        let rateVal = max(0, ev.rateSeries[hi])
                                        let anchorX = proxy.position(forX: hi) ?? (plotRect.width / 2)
                                        DSPlotFloatingTooltip(
                                            plotRect: plotRect,
                                            anchorX: anchorX,
                                            chipWidth: 144,
                                            chipHeight: 20
                                        ) {
                                            DSSingleMetricTooltipChip(
                                                title: "样本 #\(hi + 1)",
                                                valueText: "↑\(Fmt.menuRate(rateVal, unit: dsBandwidthUnit))",
                                                width: 144,
                                                height: 20,
                                                accent: DS.Colors.upload
                                            )
                                        }
                                    }
                                }
                            }
                        }
                        .frame(height: 110)
                    }

                    Divider()

                    // 主要上传 App 构成
                    VStack(alignment: .leading, spacing: DS.Space.xs) {
                        Text("应用构成")
                            .font(.system(size: 12, weight: .semibold))
                        if ev.topApps.isEmpty {
                            Text("突发时长较短，未记录到具体应用")
                                .font(DS.Typography.secondary)
                                .foregroundStyle(.secondary)
                        } else {
                            let appSum = max(1, ev.topApps.reduce(UInt64(0)) { $0 &+ $1.bytes })
                            ForEach(ev.topApps) { a in
                                let pct = min(100, Int(round(Double(a.bytes) / Double(appSum) * 100)))
                                HStack(spacing: 6) {
                                    Image(nsImage: AppResolver.shared.icon(rawName: a.process, bundleId: a.bundleId, path: a.path))
                                        .resizable()
                                        .frame(width: 16, height: 16)
                                    Text(verbatim: a.displayName)
                                        .font(DS.Typography.secondaryMedium)
                                        .lineLimit(1)
                                    if a.isProxied {
                                        Text("经代理")
                                            .font(.system(size: 8.5, weight: .semibold))
                                            .foregroundStyle(DS.Colors.download)
                                            .padding(.horizontal, 4)
                                            .padding(.vertical, 1)
                                            .background(DS.Colors.download.opacity(0.14), in: Capsule())
                                    }
                                    Spacer(minLength: 2)
                                    Text(verbatim: "\(Fmt.bytes(a.bytes)) (\(pct)%)")
                                        .font(DS.Typography.monoCaption)
                                        .foregroundStyle(DS.Colors.upload)
                                }
                            }
                        }
                    }

                    Divider()

                    // 主要目的地列表
                    VStack(alignment: .leading, spacing: DS.Space.xs) {
                        Text("主要访问去向")
                            .font(.system(size: 12, weight: .semibold))
                        if ev.topDestinations.isEmpty {
                            Text("无公网去向记录")
                                .font(DS.Typography.secondary)
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach(ev.topDestinations) { d in
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack {
                                        Text(verbatim: displayDestKey(d.destKey))
                                            .font(DS.Typography.monoCaption)
                                            .lineLimit(1)
                                        Spacer()
                                        Text(verbatim: Fmt.bytes(d.bytes))
                                            .font(DS.Typography.monoCaption)
                                            .monospacedDigit()
                                            .foregroundStyle(.secondary)
                                    }
                                    if d.isProxied || !d.serviceName.isEmpty {
                                        DSServiceBadge(name: d.serviceName, isProxiedNode: d.isProxied)
                                    }
                                }
                                .padding(6)
                                .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            }
                        }
                    }
                }
                .padding(DS.Space.md)
            } else {
                DSEmptyStateView(
                    symbol: "bolt.horizontal",
                    title: "未选中突发事件",
                    message: "当检测到持续公网上传突发后，点击任一事件卡片可在此查看速率曲线、应用构成和目的地明细。"
                )
            }
        }
    }

    private func reloadEvents(flushFirst: Bool) {
        let range = activeRangeTimestamps
        let loc = appState.locationFilter
        let work: @MainActor @Sendable () -> Void = {
            appState.db.queryUploadEventsAsync(from: range.start, to: range.end, locationFilter: loc) { list in
                dbEvents = list
                isLoading = false
                if selectedEventID == nil || !mergedEvents.contains(where: { $0.id == selectedEventID }) {
                    selectedEventID = mergedEvents.first?.id
                }
            }
        }
        if flushFirst {
            appState.collector.flushPendingAsync { work() }
        } else {
            work()
        }
    }
}
