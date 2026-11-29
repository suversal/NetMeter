import SwiftUI

/// A4 去向分析页面：按注册域名（如 icloud.com）或 /24 网段聚合公网连接，内置主流云/AI服务品牌识别与可收起 Inspector 应用构成
struct DestinationsPageView: View {
    @ObservedObject var appState: AppState
    @Environment(\.colorScheme) private var colorScheme

    enum ChannelFilter: String, CaseIterable, Identifiable {
        case all = "全部去向"
        case knownServices = "已识别云/AI服务"
        case directOnly = "直连域名与网段"
        case proxiedNodes = "代理节点"
        var id: String { rawValue }
    }

    @State private var channelFilter: ChannelFilter = .all
    @State private var customStart: Date = Calendar.current.date(byAdding: .day, value: -6, to: Date()) ?? Date()
    @State private var customEnd: Date = Date()
    @State private var rows: [DestinationSummaryRow] = []
    @State private var selectedDestID: DestinationSummaryRow.ID? = nil
    @State private var showInspector: Bool
    @State private var isLoading: Bool = true
    @State private var sortOrder: [KeyPathComparator<DestinationSummaryRow>] = [
        .init(\.wanUp, order: .reverse)
    ]

    init(appState: AppState) {
        self.appState = appState
        _showInspector = State(initialValue: appState.dashboardWindowWidth >= 1100)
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
            return (TimeBucket.startOfDay(min(customStart, customEnd)), TimeBucket.endOfDay(max(customStart, customEnd)))
        }
    }

    private var filteredRows: [DestinationSummaryRow] {
        let q = appState.sharedSearchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let base = rows.filter { r in
            switch channelFilter {
            case .all: break
            case .knownServices: if r.serviceName.isEmpty || r.isProxiedNode { return false }
            case .directOnly: if r.isProxiedNode { return false }
            case .proxiedNodes: if !r.isProxiedNode { return false }
            }
            if !q.isEmpty {
                let appMatch = r.apps.contains {
                    $0.displayName.lowercased().contains(q) || $0.process.lowercased().contains(q)
                }
                if !r.destKey.lowercased().contains(q) && !r.serviceName.lowercased().contains(q) && !appMatch {
                    return false
                }
            }
            return true
        }
        return base.sorted(using: sortOrder)
    }

    private var selectedDestination: DestinationSummaryRow? {
        guard let id = selectedDestID else { return filteredRows.first }
        return filteredRows.first(where: { $0.id == id }) ?? filteredRows.first
    }

    var body: some View {
        VStack(spacing: 0) {
            filterSubbar
            Divider()

            if isLoading && rows.isEmpty {
                VStack(spacing: DS.Space.sm) {
                    ForEach(0..<6, id: \.self) { _ in
                        DSSkeletonBar(height: 36)
                    }
                }
                .padding(DS.Space.lg)
                .frame(maxHeight: .infinity, alignment: .top)
            } else if filteredRows.isEmpty {
                DSEmptyStateView(
                    symbol: "globe.asia.australia",
                    title: "暂无公网去向记录",
                    message: "所选时间范围与位置下尚未采集到公网远端域名或网段记录。发生公网连接后将自动按注册域名与 /24 网段归并展示。",
                    actionTitle: channelFilter != .all || !appState.sharedSearchText.isEmpty ? "重置筛选条件" : nil,
                    action: channelFilter != .all || !appState.sharedSearchText.isEmpty ? {
                        channelFilter = .all
                        appState.sharedSearchText = ""
                    } : nil
                )
                .frame(maxHeight: .infinity)
            } else {
                Table(filteredRows, selection: $selectedDestID, sortOrder: $sortOrder) {
                    TableColumn("远端域名 / 网段", value: \.destKey) { row in
                        HStack(spacing: DS.Space.xs) {
                            Image(systemName: row.isProxiedNode ? "network.badge.shield.half.filled" : (row.destKey.contains("/") ? "server.rack" : "globe"))
                                .font(.system(size: 12))
                                .foregroundStyle(row.isProxiedNode ? DS.Colors.lan : DS.Colors.download)
                                .frame(width: 16)
                            Text(verbatim: row.destKey)
                                .font(DS.Typography.monoSmall)
                                .fontWeight(.medium)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                    .width(min: 138, ideal: 158, max: 290)

                    TableColumn("服务识别 / 说明", value: \.serviceName) { row in
                        if row.isProxiedNode {
                            DSServiceBadge(name: row.serviceName, isProxiedNode: true)
                        } else if !row.serviceName.isEmpty {
                            DSServiceBadge(name: row.serviceName, isProxiedNode: false)
                        } else if row.destKey.hasSuffix("/48") {
                            Text("IPv6 公网网段 (/48)")
                                .font(DS.Typography.secondary)
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                        } else if row.destKey.contains("/") {
                            Text("IPv4 公网网段 (/24)")
                                .font(DS.Typography.secondary)
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                        } else {
                            Text("标准公网域名")
                                .font(DS.Typography.secondary)
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                        }
                    }
                    .width(min: 112, ideal: 132, max: 205)

                    TableColumn("公网 ↑", value: \.wanUp) { row in
                        Text(verbatim: Fmt.bytes(row.wanUp))
                            .font(.system(size: 11.5, weight: row.wanUp > 0 ? .semibold : .regular, design: .monospaced))
                            .monospacedDigit()
                            .lineLimit(1)
                            .foregroundStyle(row.wanUp > 0 ? DS.Colors.upload : .secondary)
                            .frame(maxWidth: .infinity, minHeight: 30, alignment: .trailing)
                    }
                    .width(min: 62, ideal: 68, max: 110)

                    TableColumn("公网 ↓", value: \.wanDown) { row in
                        Text(verbatim: Fmt.bytes(row.wanDown))
                            .font(DS.Typography.monoSmall)
                            .monospacedDigit()
                            .lineLimit(1)
                            .foregroundStyle(row.wanDown > 0 ? DS.Colors.download : .secondary)
                            .frame(maxWidth: .infinity, minHeight: 30, alignment: .trailing)
                    }
                    .width(min: 62, ideal: 68, max: 110)

                    TableColumn("涉及应用") { row in
                        if let first = row.apps.first {
                            HStack(spacing: 4) {
                                Image(nsImage: AppResolver.shared.icon(rawName: first.process, bundleId: first.bundleId, path: ""))
                                    .resizable()
                                    .frame(width: 15, height: 15)
                                Text(verbatim: row.apps.count > 1 ? "\(first.displayName) 等 \(row.apps.count) 个" : first.displayName)
                                    .font(DS.Typography.secondary)
                                    .monospacedDigit()
                                    .lineLimit(1)
                            }
                            .frame(minHeight: 30)
                        } else {
                            Text("—").font(DS.Typography.secondary).foregroundStyle(.tertiary).frame(minHeight: 30)
                        }
                    }
                    .width(min: 88, ideal: 106, max: 175)

                    TableColumn("最近活跃", value: \.lastSeenTs) { row in
                        Text(verbatim: Fmt.monthDayHMFormatter.string(from: Date(timeIntervalSince1970: TimeInterval(row.lastSeenTs))))
                            .font(DS.Typography.monoCaption)
                            .monospacedDigit()
                            .lineLimit(1)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, minHeight: 30, alignment: .trailing)
                    }
                    .width(min: 80, ideal: 86, max: 125)
                }
            }
        }
        .inspector(isPresented: $showInspector) {
            destinationInspector
                .foregroundStyle(DS.Colors.primaryText(colorScheme))
                .background(DS.Colors.inspectorSurface(colorScheme))
                .environment(\.colorScheme, colorScheme)
                .inspectorColumnWidth(min: 224, ideal: 242, max: 285)
        }
        .onAppear {
            showInspector = appState.dashboardWindowWidth >= 1100
            reloadDestinations(flushFirst: false)
            appState.collector.flushPendingAsync {
                reloadDestinations(flushFirst: false)
            }
        }
        .onChange(of: appState.dashboardWindowWidth) { _, newW in
            showInspector = newW >= 1100
        }
        .onChange(of: appState.sharedTimeRange) { _, _ in reloadDestinations(flushFirst: true) }
        .onChange(of: appState.settings.selectedLocationFilterKey) { _, _ in reloadDestinations(flushFirst: false) }
        .onChange(of: customStart) { _, _ in if appState.sharedTimeRange == .custom { reloadDestinations(flushFirst: false) } }
        .onChange(of: customEnd) { _, _ in if appState.sharedTimeRange == .custom { reloadDestinations(flushFirst: false) } }
        .onChange(of: appState.dbFlushGeneration) { _, _ in
            if appState.sharedTimeRange == .today || appState.sharedTimeRange == .last7Days {
                reloadDestinations(flushFirst: false)
            }
        }
    }

    private var filterSubbar: some View {
        HStack(spacing: DS.Space.sm) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(ChannelFilter.allCases) { f in
                        let sel = channelFilter == f
                        Button {
                            channelFilter = f
                        } label: {
                            Text(verbatim: f.rawValue)
                                .font(.system(size: 11.5, weight: sel ? .semibold : .regular))
                                .foregroundStyle(sel ? DS.Colors.download : Color.primary.opacity(0.8))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 4.5)
                                .background(
                                    sel ? DS.Colors.download.opacity(0.15) : DS.Colors.subtleFill(colorScheme),
                                    in: Capsule()
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            if appState.sharedTimeRange == .custom {
                DatePicker("从", selection: $customStart, displayedComponents: .date)
                    .datePickerStyle(.compact)
                    .font(DS.Typography.secondary)
                DatePicker("至", selection: $customEnd, displayedComponents: .date)
                    .datePickerStyle(.compact)
                    .font(DS.Typography.secondary)
            }

            Spacer()

            let sumUp = filteredRows.reduce(UInt64(0)) { $0 &+ $1.wanUp }
            Text(verbatim: "共 \(filteredRows.count) 个去向 · 公网↑ \(Fmt.bytes(sumUp))")
                .font(DS.Typography.secondary)
                .monospacedDigit()
                .lineLimit(1)
                .foregroundStyle(.secondary)
                .frame(minWidth: 162, alignment: .trailing)

            Button {
                showInspector.toggle()
            } label: {
                Image(systemName: "sidebar.trailing")
                    .font(.system(size: 12, weight: .medium))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .dsTooltip(showInspector ? "收起去向详情栏" : "展开去向详情栏", id: "dest_inspector_toggle", preferredEdge: .bottom)
        }
        .padding(.horizontal, DS.Space.md)
        .frame(height: 40)
    }

    private var destinationInspector: some View {
        ScrollView {
            if let dest = selectedDestination {
                VStack(alignment: .leading, spacing: DS.Space.md) {
                    VStack(alignment: .leading, spacing: DS.Space.xs) {
                        HStack(spacing: DS.Space.xs) {
                            Image(systemName: dest.isProxiedNode ? "network.badge.shield.half.filled" : "globe.asia.australia.fill")
                                .font(.system(size: 18))
                                .foregroundStyle(dest.isProxiedNode ? DS.Colors.lan : DS.Colors.download)
                            Text(verbatim: dest.destKey)
                                .font(.system(size: 13.5, weight: .bold, design: .monospaced))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        DSServiceBadge(name: dest.serviceName, isProxiedNode: dest.isProxiedNode)
                    }

                    if dest.isProxiedNode {
                        Text("经代理的加密隧道流量在系统套接字层只能观测到代理出口服务器地址，真实目标域名对内核不可见；当应用通过 utun 暴露真实公网 IP 时会自动还原为域名。")
                            .font(DS.Typography.secondary)
                            .foregroundStyle(.secondary)
                            .padding(DS.Space.xs)
                            .background(DS.Colors.lan.opacity(0.10), in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
                    }

                    HStack(spacing: DS.Space.xs) {
                        DSCard(padding: DS.Space.xs) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("公网上传")
                                    .font(DS.Typography.secondary)
                                    .foregroundStyle(.secondary)
                                DSMetricBytesText(bytes: dest.wanUp, size: 16, color: DS.Colors.upload)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        DSCard(padding: DS.Space.xs) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("公网下载")
                                    .font(DS.Typography.secondary)
                                    .foregroundStyle(.secondary)
                                DSMetricBytesText(bytes: dest.wanDown, size: 16, color: DS.Colors.download)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: "首次出现：\(Fmt.fullDateTimeFormatter.string(from: Date(timeIntervalSince1970: TimeInterval(dest.firstSeenTs))))")
                            .font(DS.Typography.secondary)
                            .foregroundStyle(.secondary)
                        Text(verbatim: "最近活跃：\(Fmt.fullDateTimeFormatter.string(from: Date(timeIntervalSince1970: TimeInterval(dest.lastSeenTs))))")
                            .font(DS.Typography.secondary)
                            .foregroundStyle(.secondary)
                    }

                    Divider()

                    VStack(alignment: .leading, spacing: DS.Space.xs) {
                        Text(verbatim: "关联上传/下载应用 (\(dest.apps.count))")
                            .font(DS.Typography.sectionTitle)

                        let denom = max(1, dest.wanUp &+ dest.wanDown)
                        ForEach(dest.apps) { slice in
                            Button {
                                appState.openDashboard(section: .apps, focusProcess: slice.process)
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack(spacing: 6) {
                                        Image(nsImage: AppResolver.shared.icon(rawName: slice.process, bundleId: slice.bundleId, path: ""))
                                            .resizable()
                                            .frame(width: 18, height: 18)
                                        Text(verbatim: slice.displayName)
                                            .font(DS.Typography.bodyMedium)
                                            .lineLimit(1)
                                        Spacer(minLength: 4)
                                        Text(verbatim: "↑\(Fmt.bytes(slice.wanUp))")
                                            .font(DS.Typography.monoSmall)
                                            .foregroundStyle(DS.Colors.upload)
                                    }
                                    HStack {
                                        GeometryReader { geo in
                                            ZStack(alignment: .leading) {
                                                Capsule().fill(Color.primary.opacity(0.08))
                                                Capsule()
                                                    .fill(DS.Colors.uploadGradient)
                                                    .frame(width: max(4, geo.size.width * min(1.0, Double(slice.wanUp &+ slice.wanDown) / Double(denom))))
                                            }
                                        }
                                        .frame(height: 4)
                                        Text(verbatim: "↓\(Fmt.bytes(slice.wanDown))")
                                            .font(DS.Typography.monoCaption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                .padding(DS.Space.xs)
                                .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(DS.Space.md)
            } else {
                DSEmptyStateView(
                    symbol: "hand.point.left",
                    title: "选择域名查看构成",
                    message: "点击左侧任意域名或网段，即可查看向该目标传输数据的具体应用明细。"
                )
            }
        }
    }

    private func reloadDestinations(flushFirst: Bool) {
        let range = activeRangeTimestamps
        let loc = appState.locationFilter
        let work: @MainActor @Sendable () -> Void = {
            appState.db.queryDestinationsAsync(from: range.start, to: range.end, locationFilter: loc) { list in
                rows = list
                isLoading = false
                if selectedDestID == nil || !list.contains(where: { $0.id == selectedDestID }) {
                    selectedDestID = list.first?.id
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
