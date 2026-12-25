import Charts
import SwiftUI

/// A4 增强版去向分析页面：支持按「域名/网段 | 服务品牌 | 国家/地区」三维聚合透视，内置公网远端国旗识别与右侧关联应用检查器
struct DestinationsPageView: View {
    @ObservedObject var appState: AppState
    @Environment(\.colorScheme) private var colorScheme

    enum GroupDimension: String, CaseIterable, Identifiable {
        case domain = "域名 / 网段"
        case service = "服务品牌"
        case country = "国家 / 地区"
        var id: String { rawValue }
    }

    enum ChannelFilter: String, CaseIterable, Identifiable {
        case all = "全部"
        case knownServices = "已识别"
        case directOnly = "直连"
        case proxiedNodes = "代理中转"
        var id: String { rawValue }
    }

    struct AggregatedGroupRow: Identifiable {
        let id: String
        let iconFlag: String
        let title: String
        let subtitle: String
        let memberCount: Int
        let wanUp: UInt64
        let wanDown: UInt64
        let lastSeenTs: Int
        let apps: [DestinationAppSlice]
        let memberDomains: [String]
    }

    private struct SiteDetailSelection: Identifiable {
        let id: String
    }

    @State private var groupDimension: GroupDimension = .domain
    @State private var channelFilter: ChannelFilter = .all
    @State private var rows: [DestinationSummaryRow] = []
    @State private var filteredRows: [DestinationSummaryRow] = []
    @State private var aggregatedGroups: [AggregatedGroupRow] = []
    @State private var selectedDestID: DestinationSummaryRow.ID? = nil
    @State private var selectedGroupID: AggregatedGroupRow.ID? = nil
    @State private var showInspector: Bool
    @State private var userToggledInspector: Bool = false
    @State private var isLoading: Bool = true
    @State private var reloadSeq: UInt64 = 0
    @State private var siteDetailSelection: SiteDetailSelection? = nil
    @State private var sortOrder: [KeyPathComparator<DestinationSummaryRow>] = [
        .init(\.wanUp, order: .reverse)
    ]

    init(appState: AppState) {
        self.appState = appState
        _showInspector = State(initialValue: appState.dashboardWindowWidth >= 1100)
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

    private func recomputeVisibleData() {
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
                let geoMatch = appState.diagnostics.cachedGeoBadge(for: r.destKey)?.displayText.lowercased().contains(q) ?? false
                if !r.destKey.lowercased().contains(q) && !r.serviceName.lowercased().contains(q) && !appMatch && !geoMatch {
                    return false
                }
            }
            return true
        }
        let sortedFiltered = base.sorted(using: sortOrder)
        filteredRows = sortedFiltered

        guard groupDimension != .domain else {
            aggregatedGroups = []
            return
        }

        var buckets: [String: (
            flag: String,
            title: String,
            subtitle: String,
            wanUp: UInt64,
            wanDown: UInt64,
            lastSeen: Int,
            appMap: [String: DestinationAppSlice],
            domains: [String]
        )] = [:]

        for r in sortedFiltered {
            let groupKey: String
            let flag: String
            let title: String
            let sub: String

            switch groupDimension {
            case .domain:
                groupKey = r.id
                flag = ""
                title = r.destKey
                sub = r.serviceName
            case .service:
                if r.isProxiedNode {
                    groupKey = "svc::proxy_nodes"
                    flag = "🛡️"
                    title = "代理出口服务器节点"
                    sub = "经本地代理加密转发的外网节点"
                } else if !r.serviceName.isEmpty {
                    groupKey = "svc::\(r.serviceName)"
                    flag = ""
                    title = r.serviceName
                    sub = "已识别云服务 / AI / 内容平台"
                } else {
                    groupKey = "svc::other_direct"
                    flag = "🌐"
                    title = "其他直连域名与公网网段"
                    sub = "未归入特定服务品牌的常规外网连接"
                }
            case .country:
                if let geo = appState.diagnostics.cachedGeoBadge(for: r.destKey), !geo.shortLabel.isEmpty {
                    let normCountry = Self.normalizeCountryBucketName(geo.shortLabel, flag: geo.flag)
                    groupKey = "geo::\(geo.flag)_\(normCountry)"
                    flag = geo.flag.isEmpty ? "🌐" : geo.flag
                    title = normCountry
                    sub = "按远端服务器地理位置 / 网络归属聚合"
                } else if r.isProxiedNode {
                    groupKey = "geo::proxy_unknown"
                    flag = "🛡️"
                    title = "代理节点（归属解析中）"
                    sub = "代理出口远端网段"
                } else {
                    groupKey = "geo::resolving"
                    flag = "🌐"
                    title = "全球公网 / 多地任播节点"
                    sub = "泛播域名或待解析公网网段"
                }
            }

            var entry = buckets[groupKey] ?? (flag, title, sub, 0, 0, r.lastSeenTs, [:], [])
            entry.wanUp &+= r.wanUp
            entry.wanDown &+= r.wanDown
            entry.lastSeen = max(entry.lastSeen, r.lastSeenTs)
            if !entry.domains.contains(r.destKey) {
                entry.domains.append(r.destKey)
            }
            for a in r.apps {
                if var curA = entry.appMap[a.displayName] {
                    curA = DestinationAppSlice(
                        process: curA.process,
                        displayName: curA.displayName,
                        bundleId: curA.bundleId.isEmpty ? a.bundleId : curA.bundleId,
                        wanUp: curA.wanUp &+ a.wanUp,
                        wanDown: curA.wanDown &+ a.wanDown
                    )
                    entry.appMap[a.displayName] = curA
                } else {
                    entry.appMap[a.displayName] = a
                }
            }
            buckets[groupKey] = entry
        }

        aggregatedGroups = buckets.map { key, val in
            AggregatedGroupRow(
                id: key,
                iconFlag: val.flag,
                title: val.title,
                subtitle: val.subtitle,
                memberCount: val.domains.count,
                wanUp: val.wanUp,
                wanDown: val.wanDown,
                lastSeenTs: val.lastSeen,
                apps: val.appMap.values.sorted { ($0.wanUp &+ $0.wanDown) > ($1.wanUp &+ $1.wanDown) },
                memberDomains: val.domains
            )
        }
        .sorted { a, b in
            if a.wanUp != b.wanUp { return a.wanUp > b.wanUp }
            return a.wanDown > b.wanDown
        }
    }

    private static func normalizeCountryBucketName(_ label: String, flag: String) -> String {
        if flag == "🇨🇳" { return "中国大陆" }
        if flag == "🇭🇰" { return "中国香港" }
        if flag == "🇹🇼" { return "中国台湾" }
        if flag == "🇺🇸" || label.contains("美国") || label.contains("Apple") || label.contains("Microsoft") { return "美国 / 北美节点" }
        if flag == "🇯🇵" { return "日本" }
        if flag == "🇸🇬" { return "新加坡" }
        if label.contains("CDN") { return "全球任播 CDN" }
        return label
    }

    private var selectedDestination: DestinationSummaryRow? {
        guard let id = selectedDestID else { return nil }
        return filteredRows.first(where: { $0.id == id })
    }

    private var selectedGroup: AggregatedGroupRow? {
        guard let id = selectedGroupID else { return nil }
        return aggregatedGroups.first(where: { $0.id == id })
    }

    var body: some View {
        DSInspectorSplitView(isPresented: $showInspector, inspectorWidth: 236) {
            VStack(spacing: 0) {
                filterSubbar
                if appState.sharedTimeRange == .custom {
                    Divider().opacity(0.5)
                    customDateSubbar
                }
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
                        title: "暂无公网连接去向",
                        message: "当前时间与筛选条件下尚未记录到公网访问目标。产生公网传输后，将自动按域名、服务品牌与归属地归并呈现。",
                        actionTitle: channelFilter != .all || !appState.sharedSearchText.isEmpty ? "清除筛选" : nil,
                        action: channelFilter != .all || !appState.sharedSearchText.isEmpty ? {
                            channelFilter = .all
                            appState.sharedSearchText = ""
                        } : nil
                    )
                    .frame(maxHeight: .infinity)
                } else if groupDimension == .domain {
                    domainTable
                        .environment(\.defaultMinListRowHeight, 38)
                } else {
                    groupedDimensionTable
                        .environment(\.defaultMinListRowHeight, 42)
                }
            }
        } inspector: {
            destinationInspector
                .foregroundStyle(DS.Colors.primaryText(colorScheme))
        }
        .onAppear {
            if !userToggledInspector {
                showInspector = appState.dashboardWindowWidth >= 1100
            }
            if let req = appState.requestedDestinationsGroup {
                groupDimension = req
                appState.requestedDestinationsGroup = nil
            }
            reloadDestinations(flushFirst: false)
        }
        .onChange(of: appState.requestedDestinationsGroup) { _, newReq in
            if let req = newReq {
                groupDimension = req
                appState.requestedDestinationsGroup = nil
            }
        }
        .onChange(of: appState.dashboardWindowWidth) { _, newW in
            if !userToggledInspector {
                showInspector = newW >= 1100
            }
        }
        .onChange(of: channelFilter) { _, _ in recomputeVisibleData() }
        .onChange(of: groupDimension) { _, _ in recomputeVisibleData() }
        .onChange(of: sortOrder) { _, _ in recomputeVisibleData() }
        .onChange(of: appState.sharedSearchText) { _, _ in recomputeVisibleData() }
        .onChange(of: appState.geoBadgesVersionTick) { _, _ in recomputeVisibleData() }
        .onChange(of: appState.sharedTimeRange) { _, _ in reloadDestinations(flushFirst: true) }
        .onChange(of: appState.settings.selectedLocationFilterKey) { _, _ in reloadDestinations(flushFirst: false) }
        .onChange(of: appState.sharedCustomStart) { _, _ in if appState.sharedTimeRange == .custom { reloadDestinations(flushFirst: false) } }
        .onChange(of: appState.sharedCustomEnd) { _, _ in if appState.sharedTimeRange == .custom { reloadDestinations(flushFirst: false) } }
        .onChange(of: appState.dbFlushGeneration) { _, _ in
            if appState.sharedTimeRange != .yesterday {
                reloadDestinations(flushFirst: false)
            }
        }
        .sheet(item: $siteDetailSelection) { sel in
            SiteMonitorDetailSheet(
                appState: appState,
                domain: sel.id,
                rangeTimestamps: activeRangeTimestamps
            )
        }
    }

    private func toggleDestSort<V: Comparable>(_ kp: KeyPath<DestinationSummaryRow, V>) {
        if let first = sortOrder.first, first.keyPath == kp {
            sortOrder = [KeyPathComparator(kp, order: first.order == .forward ? .reverse : .forward)]
        } else {
            sortOrder = [KeyPathComparator(kp, order: .reverse)]
        }
    }

    private func destSortArrow<V: Comparable>(for kp: KeyPath<DestinationSummaryRow, V>) -> String? {
        guard let first = sortOrder.first, first.keyPath == kp else { return nil }
        return first.order == .forward ? "chevron.up" : "chevron.down"
    }

    private func destSortHeader<V: Comparable>(
        title: String,
        kp: KeyPath<DestinationSummaryRow, V>,
        alignment: Alignment
    ) -> some View {
        let arrow = destSortArrow(for: kp)
        return Button {
            toggleDestSort(kp)
        } label: {
            HStack(spacing: 3) {
                if alignment == .trailing { Spacer(minLength: 0) }
                Text(verbatim: title)
                    .font(.system(size: 11, weight: arrow != nil ? .semibold : .medium))
                    .foregroundStyle(arrow != nil ? .primary : .secondary)
                    .lineLimit(1)
                if let arrow {
                    Image(systemName: arrow)
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(DS.Colors.download)
                }
                if alignment == .leading { Spacer(minLength: 0) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .dsPointingHand()
    }

    private var domainTable: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                destSortHeader(title: "远端域名 / 网段", kp: \.destKey, alignment: .leading)
                    .frame(minWidth: 160, maxWidth: .infinity, alignment: .leading)

                destSortHeader(title: "归属地 / 服务", kp: \.serviceName, alignment: .leading)
                    .frame(width: 158, alignment: .leading)

                destSortHeader(title: "公网 ↑", kp: \.wanUp, alignment: .trailing)
                    .frame(width: 84, alignment: .trailing)

                destSortHeader(title: "公网 ↓", kp: \.wanDown, alignment: .trailing)
                    .frame(width: 84, alignment: .trailing)

                Text("关联应用")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 140, alignment: .leading)

                destSortHeader(title: "最近活跃", kp: \.lastSeenTs, alignment: .trailing)
                    .frame(width: 88, alignment: .trailing)
            }
            .padding(.horizontal, DS.Space.md)
            .frame(height: 30)
            .background(colorScheme == .dark ? Color.white.opacity(0.025) : Color.black.opacity(0.02))

            Divider().opacity(0.55)

            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(filteredRows) { row in
                        let isSelected = (selectedDestID == row.id)
                        let cleanKey = DestinationAnalyzer.cleanDisplayKey(row.destKey)
                        let shownKey = displayDestKey(row.destKey)
                        let geo = appState.diagnostics.cachedGeoBadge(for: row.destKey)

                        Button {
                            selectedDestID = row.id
                            if !showInspector { showInspector = true }
                        } label: {
                            HStack(spacing: 12) {
                                HStack(spacing: DS.Space.xs) {
                                    if let geo, !geo.flag.isEmpty {
                                        Text(verbatim: geo.flag)
                                            .font(.system(size: 13))
                                            .frame(width: 18)
                                    } else {
                                        Image(systemName: row.isProxiedNode ? "network.badge.shield.half.filled" : (cleanKey.contains("/") ? "server.rack" : "globe"))
                                            .font(.system(size: 12))
                                            .foregroundStyle(row.isProxiedNode ? DS.Colors.lan : DS.Colors.download)
                                            .frame(width: 18)
                                    }
                                    Text(verbatim: shownKey)
                                        .font(.system(size: 12, weight: .medium, design: .monospaced))
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                        .layoutPriority(1)
                                }
                                .frame(minWidth: 160, maxWidth: .infinity, alignment: .leading)
                                .clipped()

                                HStack(spacing: 5) {
                                    if let geo, !geo.shortLabel.isEmpty {
                                        Text(verbatim: geo.shortLabel)
                                            .font(.system(size: 10, weight: .medium))
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(DS.Colors.subtleFill(colorScheme), in: Capsule())
                                            .overlay(Capsule().strokeBorder(DS.Colors.cardBorder(colorScheme), lineWidth: 0.8))
                                    }

                                    if row.isProxiedNode {
                                        DSServiceBadge(name: row.serviceName, isProxiedNode: true)
                                    } else if !row.serviceName.isEmpty {
                                        DSServiceBadge(name: row.serviceName, isProxiedNode: false)
                                    } else if cleanKey.hasSuffix("/48") {
                                        Text("IPv6 网段")
                                            .font(DS.Typography.secondary)
                                            .foregroundStyle(.tertiary)
                                            .lineLimit(1)
                                    } else if cleanKey.contains("/") {
                                        Text("IPv4 网段")
                                            .font(DS.Typography.secondary)
                                            .foregroundStyle(.tertiary)
                                            .lineLimit(1)
                                    }
                                }
                                .frame(width: 158, alignment: .leading)
                                .clipped()

                                DSTableBytesText(bytes: row.wanUp, color: DS.Colors.upload)
                                    .frame(width: 84, alignment: .trailing)

                                DSTableBytesText(bytes: row.wanDown, color: DS.Colors.download, weight: .medium)
                                    .frame(width: 84, alignment: .trailing)

                                Group {
                                    if let first = row.apps.first {
                                        HStack(spacing: 5) {
                                            Image(nsImage: AppResolver.shared.icon(rawName: first.process, bundleId: first.bundleId, path: ""))
                                                .resizable()
                                                .frame(width: 15, height: 15)
                                            Text(verbatim: row.apps.count > 1 ? "\(first.displayName) 等 \(row.apps.count) 项" : first.displayName)
                                                .font(DS.Typography.secondary)
                                                .monospacedDigit()
                                                .lineLimit(1)
                                        }
                                    } else {
                                        Text("—").font(DS.Typography.secondary).foregroundStyle(.quaternary)
                                    }
                                }
                                .frame(width: 140, alignment: .leading)
                                .clipped()

                                Text(verbatim: Fmt.compactRecentTime(row.lastSeenTs))
                                    .font(.system(size: 11, weight: .regular, design: .rounded))
                                    .monospacedDigit()
                                    .lineLimit(1)
                                    .foregroundStyle(.secondary)
                                    .frame(width: 88, alignment: .trailing)
                            }
                            .padding(.horizontal, DS.Space.sm + 2)
                            .frame(minHeight: 42)
                            .background {
                                if isSelected {
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .fill(DS.Glass.Accent.blue.opacity(colorScheme == .dark ? 0.22 : 0.14))
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                                .strokeBorder(DS.Glass.Accent.blue.opacity(0.42), lineWidth: 0.75)
                                        )
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .dsPointingHand()

                        if !isSelected {
                            Divider()
                                .opacity(0.28)
                                .padding(.horizontal, DS.Space.sm)
                        }
                    }
                }
                .padding(.horizontal, DS.Space.xs)
                .padding(.vertical, 4)
            }
        }
    }

    private var groupedDimensionTable: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text(groupDimension == .country ? "国家 / 地区归属" : "服务品牌分组")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 180, maxWidth: .infinity, alignment: .leading)

                Text("公网 ↑")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 96, alignment: .trailing)

                Text("公网 ↓")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 96, alignment: .trailing)

                Text("主要应用")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 170, alignment: .leading)
            }
            .padding(.horizontal, DS.Space.md)
            .frame(height: 30)
            .background(colorScheme == .dark ? Color.white.opacity(0.025) : Color.black.opacity(0.02))

            Divider().opacity(0.55)

            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(aggregatedGroups) { grp in
                        let isSelected = (selectedGroupID == grp.id)
                        Button {
                            selectedGroupID = grp.id
                            if !showInspector { showInspector = true }
                        } label: {
                            HStack(spacing: 12) {
                                HStack(spacing: 8) {
                                    if !grp.iconFlag.isEmpty {
                                        Text(verbatim: grp.iconFlag)
                                            .font(.system(size: 14))
                                            .frame(width: 20)
                                    } else {
                                        let info = DestinationAnalyzer.serviceInfo(forServiceName: grp.title)
                                        Image(systemName: info.symbol)
                                            .font(.system(size: 12.5, weight: .semibold))
                                            .foregroundStyle(info.color)
                                            .frame(width: 20)
                                    }
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(verbatim: grp.title)
                                            .font(DS.Typography.bodyMedium)
                                            .lineLimit(1)
                                        Text(verbatim: "涵盖 \(grp.memberCount) 个域名 / 网段")
                                            .font(.system(size: 10))
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                }
                                .frame(minWidth: 180, maxWidth: .infinity, alignment: .leading)
                                .clipped()

                                DSTableBytesText(bytes: grp.wanUp, color: DS.Colors.upload)
                                    .frame(width: 96, alignment: .trailing)

                                DSTableBytesText(bytes: grp.wanDown, color: DS.Colors.download, weight: .medium)
                                    .frame(width: 96, alignment: .trailing)

                                Group {
                                    if let first = grp.apps.first {
                                        HStack(spacing: 5) {
                                            Image(nsImage: AppResolver.shared.icon(rawName: first.process, bundleId: first.bundleId, path: ""))
                                                .resizable()
                                                .frame(width: 16, height: 16)
                                            Text(verbatim: grp.apps.count > 1 ? "\(first.displayName) 等 \(grp.apps.count) 项" : first.displayName)
                                                .font(DS.Typography.secondary)
                                                .lineLimit(1)
                                        }
                                    } else {
                                        Text("—").font(DS.Typography.secondary).foregroundStyle(.quaternary)
                                    }
                                }
                                .frame(width: 170, alignment: .leading)
                                .clipped()
                            }
                            .padding(.horizontal, DS.Space.sm + 2)
                            .frame(minHeight: 42)
                            .background {
                                if isSelected {
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .fill(DS.Glass.Accent.blue.opacity(colorScheme == .dark ? 0.22 : 0.14))
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                                .strokeBorder(DS.Glass.Accent.blue.opacity(0.42), lineWidth: 0.75)
                                        )
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .dsPointingHand()

                        if !isSelected {
                            Divider()
                                .opacity(0.28)
                                .padding(.horizontal, DS.Space.sm)
                        }
                    }
                }
                .padding(.horizontal, DS.Space.xs)
                .padding(.vertical, 4)
            }
        }
    }

    private var filterSubbar: some View {
        HStack(spacing: DS.Space.sm) {
            DSSegmentedControl(
                selection: $groupDimension,
                options: GroupDimension.allCases.map { DSSegmentedOption($0, $0.rawValue) }
            )

            Divider().frame(height: 16)

            DSSegmentedControl(
                selection: $channelFilter,
                options: ChannelFilter.allCases.map { DSSegmentedOption($0, $0.rawValue) }
            )

            Spacer(minLength: 4)

            let sumUp = filteredRows.reduce(UInt64(0)) { $0 &+ $1.wanUp }
            let sumDown = filteredRows.reduce(UInt64(0)) { $0 &+ $1.wanDown }
            HStack(spacing: 8) {
                HStack(spacing: 3) {
                    Text("公网↑").font(DS.Typography.secondary).foregroundStyle(.secondary)
                    DSTableBytesText(bytes: sumUp, color: DS.Colors.upload, fontSize: 11.5, mutedWhenZero: false)
                }
                HStack(spacing: 3) {
                    Text("公网↓").font(DS.Typography.secondary).foregroundStyle(.secondary)
                    DSTableBytesText(bytes: sumDown, color: DS.Colors.download, fontSize: 11.5, mutedWhenZero: false)
                }
            }
            .fixedSize(horizontal: true, vertical: false)

            Text(verbatim: "\(filteredRows.count) 项")
                .font(DS.Typography.secondary)
                .monospacedDigit()
                .lineLimit(1)
                .foregroundStyle(.secondary)
                .fixedSize()

            DSInfoHint(
                text: "查看本机流量发往的网站域名、云服务品牌（如 GitHub、Anthropic、iCloud）与国家/地区；点击任意行可在右侧反查发起连接的应用。",
                id: "dest_page_guide",
                preferredEdge: .bottom
            )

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
            .dsPointingHand()
            .fixedSize()
            .accessibilityLabel(showInspector ? "收起去向详情栏" : "展开去向详情栏")
            .dsTooltip(showInspector ? "收起详情栏" : "展开详情栏", id: "dest_inspector_toggle", preferredEdge: .bottom)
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

    private var destinationInspector: some View {
        ScrollView {
            if groupDimension != .domain, let grp = selectedGroup {
                VStack(alignment: .leading, spacing: DS.Space.md) {
                    HStack(spacing: 8) {
                        if !grp.iconFlag.isEmpty {
                            Text(verbatim: grp.iconFlag).font(.system(size: 20))
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: grp.title)
                                .font(.system(size: 14, weight: .bold))
                            Text(verbatim: grp.subtitle)
                                .font(DS.Typography.secondary)
                                .foregroundStyle(.secondary)
                        }
                    }

                    HStack(spacing: DS.Space.xs) {
                        DSCard(padding: DS.Space.xs) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("公网上传").font(DS.Typography.secondary).foregroundStyle(.secondary)
                                DSMetricBytesText(bytes: grp.wanUp, size: 16, color: DS.Colors.upload)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        DSCard(padding: DS.Space.xs) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("公网下载").font(DS.Typography.secondary).foregroundStyle(.secondary)
                                DSMetricBytesText(bytes: grp.wanDown, size: 16, color: DS.Colors.download)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }

                    Divider()

                    VStack(alignment: .leading, spacing: DS.Space.xs) {
                        Text(verbatim: "关联应用 (\(grp.apps.count))")
                            .font(DS.Typography.sectionTitle)

                        let denom = max(1, grp.wanUp &+ grp.wanDown)
                        ForEach(grp.apps.prefix(8)) { slice in
                            inspectorAppSliceRow(slice, denom: denom)
                        }
                    }

                    Divider()

                    VStack(alignment: .leading, spacing: 5) {
                        Text(verbatim: "包含远端目标 (\(grp.memberDomains.count))")
                            .font(DS.Typography.sectionTitle)

                        ForEach(grp.memberDomains.prefix(12), id: \.self) { dom in
                            Text(verbatim: displayDestKey(dom))
                                .font(DS.Typography.monoCaption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                }
                .padding(DS.Space.md)
            } else if let dest = selectedDestination {
                let geo = appState.diagnostics.cachedGeoBadge(for: dest.destKey)
                let cleanDestKey = DestinationAnalyzer.cleanDisplayKey(dest.destKey)
                let shownDestKey = displayDestKey(dest.destKey)
                VStack(alignment: .leading, spacing: DS.Space.md) {
                    VStack(alignment: .leading, spacing: DS.Space.xs) {
                        HStack(spacing: DS.Space.xs) {
                            if let geo, !geo.flag.isEmpty {
                                Text(verbatim: geo.flag).font(.system(size: 18))
                            } else {
                                Image(systemName: dest.isProxiedNode ? "network.badge.shield.half.filled" : "globe.asia.australia.fill")
                                    .font(.system(size: 18))
                                    .foregroundStyle(dest.isProxiedNode ? DS.Colors.lan : DS.Colors.download)
                            }
                            Text(verbatim: shownDestKey)
                                .font(.system(size: 13.5, weight: .bold, design: .monospaced))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        if (geo != nil && !(geo?.displayText.isEmpty ?? true)) || !dest.serviceName.isEmpty || dest.isProxiedNode {
                            HStack(spacing: 6) {
                                if let geo, !geo.displayText.isEmpty {
                                    Text(verbatim: geo.displayText)
                                        .font(.system(size: 10.5, weight: .medium))
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 2)
                                        .background(DS.Colors.subtleFill(colorScheme), in: Capsule())
                                }
                                DSServiceBadge(name: dest.serviceName, isProxiedNode: dest.isProxiedNode)
                                Spacer(minLength: 0)
                            }
                        }

                        HStack(spacing: 6) {
                            Button {
                                siteDetailSelection = SiteDetailSelection(id: cleanDestKey)
                            } label: {
                                DSAuroraActionButtonLabel(title: "分时监控", icon: "chart.bar.xaxis")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.plain)
                            .dsPointingHand()
                            .dsTooltip("展开该站点的分小时上传/下载柱状图、夜间时段统计与实时连接快照", id: "dest_site_drilldown")

                            let resolvedAuditTarget: String? = {
                                if !cleanDestKey.contains("/") {
                                    return cleanDestKey
                                }
                                // 聚合网段（如 154.21.87.0/24）尝试从当前活跃连接中匹配一个真实访问过的 IP
                                let prefix = cleanDestKey.split(separator: "/").first.map(String.init) ?? ""
                                let parts = prefix.split(separator: ".")
                                if parts.count == 4 {
                                    let netPrefix = parts.prefix(3).joined(separator: ".") + "."
                                    if let hit = appState.activeConnections.first(where: { $0.remoteAddress.hasPrefix(netPrefix) }) {
                                        return hit.remoteAddress
                                    }
                                }
                                return nil
                            }()

                            Button {
                                guard let target = resolvedAuditTarget else { return }
                                appState.inspectTargetInIPAudit(target)
                                appState.showDashboardToast("已跳转 IP 体检并自动深查 \(target)")
                            } label: {
                                DSAuroraActionButtonLabel(
                                    title: resolvedAuditTarget != nil ? "深查目标" : "网段不可直查",
                                    icon: "bolt.shield"
                                )
                                .frame(maxWidth: .infinity)
                                .opacity(resolvedAuditTarget != nil ? 1.0 : 0.48)
                            }
                            .buttonStyle(.plain)
                            .disabled(resolvedAuditTarget == nil)
                            .dsPointingHand()
                            .dsTooltip(
                                resolvedAuditTarget.map { target in
                                    cleanDestKey.contains("/")
                                        ? "将使用该网段当前活跃 IP（\(target)）自动跳转至 IP 体检中心深查"
                                        : "自动跳转至 IP 体检中心并立即深查「\(target)」（域名按当前 DNS 解析结果查询）"
                                } ?? "该条目为聚合网段（\(cleanDestKey)），当前无对应活跃单 IP，无法直接按单个 IP 深查",
                                id: "dest_deep_ip_audit"
                            )
                        }
                    }

                    if dest.isProxiedNode {
                        Text("该流量经本地代理加密中转，系统仅能记录到代理节点地址；若代理开启 TUN 虚拟网卡，部分直连公网 IP 可自动还原为具体域名。")
                            .font(DS.Typography.secondary)
                            .foregroundStyle(.secondary)
                            .lineSpacing(2)
                            .padding(DS.Space.xs)
                            .background(DS.Colors.lan.opacity(0.10), in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
                    }

                    HStack(spacing: DS.Space.xs) {
                        DSCard(padding: DS.Space.xs) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("公网上传").font(DS.Typography.secondary).foregroundStyle(.secondary)
                                DSMetricBytesText(bytes: dest.wanUp, size: 16, color: DS.Colors.upload)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        DSCard(padding: DS.Space.xs) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("公网下载").font(DS.Typography.secondary).foregroundStyle(.secondary)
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
                            inspectorAppSliceRow(slice, denom: denom)
                        }
                    }
                }
                .padding(DS.Space.md)
            } else {
                DSEmptyStateView(
                    symbol: "globe",
                    title: "未选择去向",
                    message: "点击左侧任意一行查看该去向由哪些应用发起连接。"
                )
            }
        }
    }

    private func inspectorAppSliceRow(_ slice: DestinationAppSlice, denom: UInt64) -> some View {
        Button {
            appState.openDashboard(section: .apps, focusProcess: slice.process)
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Image(nsImage: AppResolver.shared.icon(rawName: slice.process, bundleId: slice.bundleId, path: ""))
                        .resizable()
                        .frame(width: 16, height: 16)
                    Text(verbatim: slice.displayName)
                        .font(DS.Typography.secondaryMedium)
                        .lineLimit(1)
                    Spacer()
                    Text(verbatim: "↑\(Fmt.bytes(slice.wanUp))")
                        .font(DS.Typography.monoCaption)
                        .monospacedDigit()
                        .foregroundStyle(DS.Colors.upload)
                }
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.primary.opacity(0.07))
                        Capsule()
                            .fill(DS.Colors.uploadGradient)
                            .frame(width: min(geo.size.width, max(4, geo.size.width * min(1.0, max(0.0, Double(slice.wanUp &+ slice.wanDown) / Double(denom))))))
                    }
                }
                .frame(height: 4)
            }
            .padding(DS.Space.xs)
            .background(DS.Colors.cardSurface(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
        }
        .buttonStyle(.plain)
        .dsPointingHand()
    }

    private func reloadDestinations(flushFirst: Bool) {
        reloadSeq &+= 1
        let seq = reloadSeq
        let range = activeRangeTimestamps
        let loc = appState.locationFilter

        let queryBlock: @MainActor @Sendable () -> Void = {
            appState.db.queryDestinationsAsync(
                from: range.start,
                to: range.end,
                locationFilter: loc
            ) { fetched in
                guard reloadSeq == seq else { return }
                rows = fetched
                recomputeVisibleData()
                isLoading = false
                if let cur = selectedDestID, !fetched.contains(where: { $0.id == cur }) {
                    selectedDestID = nil
                }
                appState.diagnostics.prefetchGeoBadges(for: Array(fetched.prefix(25).map(\.destKey)))
            }
        }

        if flushFirst {
            appState.collector.flushPendingAsync { queryBlock() }
        } else {
            queryBlock()
        }
    }
}

// MARK: - 单站点专属分时流量监控与异常钻取面板

private struct SiteMonitorDetailSheet: View {
    enum ChartMetric: String, CaseIterable, Identifiable {
        case upload = "上传 ↑"
        case download = "下载 ↓"
        var id: String { rawValue }
    }

    enum ChartUnitMode: String, CaseIterable, Identifiable {
        case rate = "平均速率"
        case bytes = "小时总量"
        var id: String { rawValue }
    }

    @ObservedObject var appState: AppState
    let domain: String
    let rangeTimestamps: (start: Int, end: Int)

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dsBandwidthUnit) private var envUnit

    @State private var hourlyPoints: [DestinationHourlyPoint] = []
    @State private var appSlices: [DestinationAppSlice] = []
    @State private var isLoading: Bool = true
    @State private var reloadSeq: UInt64 = 0
    @State private var metric: ChartMetric = .upload
    @State private var unitMode: ChartUnitMode = .rate
    @State private var hoveredHourTs: Int? = nil

    private var cleanDomain: String {
        DestinationAnalyzer.cleanDisplayKey(domain).lowercased()
    }

    private var liveConnections: [ActiveConnection] {
        appState.activeConnections.filter { conn in
            let host = conn.remoteHostname.lowercased()
            let addr = conn.remoteAddress.lowercased()
            return host == cleanDomain
                || host.hasSuffix(".\(cleanDomain)")
                || addr == cleanDomain
        }
        .sorted { ($0.totalBytesOut &+ $0.totalBytesIn) > ($1.totalBytesOut &+ $1.totalBytesIn) }
    }

    private var totalUp: UInt64 {
        hourlyPoints.reduce(UInt64(0)) { $0 &+ $1.wanUp }
    }

    private var totalDown: UInt64 {
        hourlyPoints.reduce(UInt64(0)) { $0 &+ $1.wanDown }
    }

    private var nightIdleUp: UInt64 {
        let cal = Calendar.autoupdatingCurrent
        return hourlyPoints.reduce(UInt64(0)) { acc, pt in
            let hr = cal.component(.hour, from: Date(timeIntervalSince1970: TimeInterval(pt.hourTs)))
            return (hr >= 0 && hr < 7) ? (acc &+ pt.wanUp) : acc
        }
    }

    private var peakHourInfo: (bytes: UInt64, rate: Double, label: String) {
        var bestBytes: UInt64 = 0
        var bestTs: Int = 0
        for pt in hourlyPoints {
            let v = metric == .upload ? pt.wanUp : pt.wanDown
            if v > bestBytes {
                bestBytes = v
                bestTs = pt.hourTs
            }
        }
        let lbl = bestTs > 0
            ? Fmt.shortStartTimeFormatter.string(from: Date(timeIntervalSince1970: TimeInterval(bestTs)))
            : "—"
        return (bestBytes, Double(bestBytes) / 3600.0, lbl)
    }

    private var isHighUploadAnomaly: Bool {
        totalUp >= 50 * 1024 * 1024 && totalUp > max(1, totalDown) * 20
    }

    private var ratioLabel: String {
        guard totalUp > 0 else { return "0 : 1" }
        if totalDown == 0 { return "纯上传" }
        let ratio = Double(totalUp) / Double(totalDown)
        return ratio >= 10 ? String(format: "%.0f : 1", ratio) : String(format: "%.1f : 1", ratio)
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: DS.Space.md) {
                    summaryCardsRow
                    hourlyChartCard
                    bottomDetailSplit
                }
                .padding(DS.Space.lg)
            }
        }
        .frame(width: 900, height: 640)
        .background(
            ZStack {
                if colorScheme == .dark {
                    Color(red: 0.082, green: 0.102, blue: 0.150)
                    LiquidGlassAuroraBackdrop(intensity: 0.95)
                } else {
                    Color(nsColor: .windowBackgroundColor)
                }
            }
        )
        .onAppear { reloadData(flushFirst: true) }
        .onChange(of: appState.dbFlushGeneration) { _, _ in reloadData(flushFirst: false) }
    }

    private var headerBar: some View {
        let shownDomain = Fmt.maskIP(cleanDomain, masked: appState.settings.maskPublicIPs)
        return HStack(spacing: DS.Space.sm) {
            Image(systemName: "waveform.path.ecg.rectangle.fill")
                .font(.system(size: 16))
                .foregroundStyle(DS.Colors.upload)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text(verbatim: shownDomain)
                        .font(.system(size: 15, weight: .bold, design: .monospaced))
                    if isHighUploadAnomaly {
                        DSStatusBadge(level: .anomaly, customText: "高上行低回包异常 (\(ratioLabel))")
                    }
                }
                Text("单站点分时上传 / 下载趋势、夜间后台时段统计与实时活跃连接快照")
                    .font(DS.Typography.secondary)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Button {
                reloadData(flushFirst: true)
            } label: {
                DSAuroraActionButtonLabel(title: "刷新", icon: "arrow.clockwise")
            }
            .buttonStyle(.plain)
            .dsPointingHand()

            Button {
                dismiss()
            } label: {
                DSAuroraActionButtonLabel(title: "关闭", prominent: true)
            }
            .buttonStyle(.plain)
            .dsPointingHand()
            .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, DS.Space.lg)
        .padding(.vertical, DS.Space.md)
    }

    private var summaryCardsRow: some View {
        let liveUp = liveConnections.reduce(UInt64(0)) { $0 &+ $1.totalBytesOut }
        let liveDown = liveConnections.reduce(UInt64(0)) { $0 &+ $1.totalBytesIn }
        let peak = peakHourInfo
        let nightPct = totalUp > 0 ? Int((Double(nightIdleUp) / Double(totalUp) * 100.0).rounded()) : 0

        return HStack(spacing: DS.Space.sm) {
            DSCard(padding: DS.Space.md) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("区间站点累计流量")
                        .font(DS.Typography.secondaryMedium)
                        .foregroundStyle(.secondary)
                    HStack(spacing: 10) {
                        Text(verbatim: "↑ \(Fmt.bytes(totalUp))")
                            .font(.system(size: 18, weight: .bold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(DS.Colors.upload)
                        Text(verbatim: "↓ \(Fmt.bytes(totalDown))")
                            .font(.system(size: 18, weight: .bold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(DS.Colors.download)
                    }
                    Text(verbatim: "上传/下载比 \(ratioLabel) · 关联 \(appSlices.count) 个应用")
                        .font(DS.Typography.monoCaption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            DSCard(padding: DS.Space.md) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(metric == .upload ? "峰值小时上传速率" : "峰值小时下载速率")
                        .font(DS.Typography.secondaryMedium)
                        .foregroundStyle(.secondary)
                    Text(verbatim: Fmt.menuRate(peak.rate, unit: envUnit))
                        .font(.system(size: 18, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(metric == .upload ? DS.Colors.upload : DS.Colors.download)
                    Text(verbatim: "峰值时段 \(peak.label)（\(Fmt.bytes(peak.bytes))）· 夜间 0–7h 占 \(nightPct)%")
                        .font(DS.Typography.monoCaption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            DSCard(padding: DS.Space.md) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("当前活跃连接快照")
                        .font(DS.Typography.secondaryMedium)
                        .foregroundStyle(.secondary)
                    Text(verbatim: "\(liveConnections.count) 条活跃连接")
                        .font(.system(size: 18, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(liveConnections.isEmpty ? Color.secondary : DS.Colors.lan)
                    Text(verbatim: "当前连接累计 ↑ \(Fmt.bytes(liveUp)) / ↓ \(Fmt.bytes(liveDown))")
                        .font(DS.Typography.monoCaption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var hourlyChartCard: some View {
        let displayPoints = hourlyPoints.suffix(48)
        return DSCard(padding: DS.Space.md) {
            VStack(alignment: .leading, spacing: DS.Space.sm) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("分小时流量与速率趋势")
                            .font(DS.Typography.sectionTitle)
                        Text("橙色高亮代表凌晨 00:00–07:00 无人值守时段，便于快速发现夜间后台偷跑")
                            .font(DS.Typography.secondary)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    DSSegmentedControl(
                        selection: $metric,
                        options: ChartMetric.allCases.map { DSSegmentedOption($0, $0.rawValue) },
                        height: 24,
                        fontSize: 10.5,
                        horizontalPadding: 8
                    )
                    DSSegmentedControl(
                        selection: $unitMode,
                        options: ChartUnitMode.allCases.map { DSSegmentedOption($0, $0.rawValue) },
                        height: 24,
                        fontSize: 10.5,
                        horizontalPadding: 8
                    )
                }

                if isLoading && hourlyPoints.isEmpty {
                    ProgressView("正在加载站点分时数据…")
                        .frame(maxWidth: .infinity, minHeight: 190)
                } else if displayPoints.isEmpty {
                    DSEmptyStateView(
                        symbol: "chart.bar.xaxis",
                        title: "暂无该站点的分小时记录",
                        message: "当前统计时间段内尚未记录到发往该域名的公网流量。"
                    )
                    .frame(height: 190)
                } else {
                    Chart {
                        ForEach(Array(displayPoints)) { pt in
                            let date = Date(timeIntervalSince1970: TimeInterval(pt.hourTs))
                            let bytes = metric == .upload ? pt.wanUp : pt.wanDown
                            let val: Double = unitMode == .rate ? (Double(bytes) / 3600.0) : Double(bytes)
                            let barColor: Color = metric == .upload ? DS.Colors.upload : DS.Colors.download

                            BarMark(
                                x: .value("时段", date, unit: .hour),
                                y: .value("数值", val)
                            )
                            .foregroundStyle(barColor.opacity(hoveredHourTs == pt.hourTs ? 1.0 : 0.85))
                            .cornerRadius(3)
                        }
                    }
                    .chartYAxis {
                        AxisMarks(position: .leading, values: .automatic(desiredCount: 4)) { value in
                            AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5, dash: [3, 3]))
                                .foregroundStyle(DS.Colors.chartGrid)
                            AxisValueLabel {
                                if let v = value.as(Double.self) {
                                    Text(verbatim: unitMode == .rate ? Fmt.menuRate(v, unit: envUnit) : Fmt.bytes(UInt64(max(0, v))))
                                        .font(DS.Typography.monoCaption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                    .chartXAxis {
                        AxisMarks(values: .automatic(desiredCount: 8)) { value in
                            AxisValueLabel {
                                if let d = value.as(Date.self) {
                                    Text(verbatim: Fmt.timeHMFormatter.string(from: d))
                                        .font(DS.Typography.monoCaption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                    .frame(height: 190)
                }
            }
        }
    }

    private var bottomDetailSplit: some View {
        HStack(alignment: .top, spacing: DS.Space.md) {
            DSCard(padding: DS.Space.md) {
                VStack(alignment: .leading, spacing: DS.Space.xs) {
                    HStack {
                        Text(verbatim: "实时活跃连接 (\(liveConnections.count))")
                            .font(DS.Typography.sectionTitle)
                        Spacer()
                        Text("Process · Host:Port · ↑ / ↓")
                            .font(DS.Typography.monoCaption)
                            .foregroundStyle(.tertiary)
                    }
                    Divider()
                    if liveConnections.isEmpty {
                        Text("当前没有正在连向该站点的活跃 Socket 连接。")
                            .font(DS.Typography.secondary)
                            .foregroundStyle(.secondary)
                            .padding(.vertical, 12)
                    } else {
                        ForEach(liveConnections.prefix(8)) { conn in
                            HStack(spacing: 8) {
                                Text(verbatim: conn.displayName)
                                    .font(DS.Typography.secondaryMedium)
                                    .lineLimit(1)
                                    .frame(width: 96, alignment: .leading)
                                let hostDisplay = conn.remoteHostname.isEmpty
                                    ? Fmt.maskIP(conn.remoteAddress, masked: appState.settings.maskPublicIPs)
                                    : conn.remoteHostname
                                Text(verbatim: "\(hostDisplay):\(conn.remotePort)")
                                    .font(DS.Typography.monoCaption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer()
                                Text(verbatim: "↑\(Fmt.bytes(conn.totalBytesOut))")
                                    .font(DS.Typography.monoCaption)
                                    .foregroundStyle(DS.Colors.upload)
                                Text(verbatim: "↓\(Fmt.bytes(conn.totalBytesIn))")
                                    .font(DS.Typography.monoCaption)
                                    .foregroundStyle(DS.Colors.download)
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity)

            DSCard(padding: DS.Space.md) {
                VStack(alignment: .leading, spacing: DS.Space.xs) {
                    Text(verbatim: "区间关联进程 (\(appSlices.count))")
                        .font(DS.Typography.sectionTitle)
                    Divider()
                    if appSlices.isEmpty {
                        Text("暂无历史关联进程明细。")
                            .font(DS.Typography.secondary)
                            .foregroundStyle(.secondary)
                            .padding(.vertical, 12)
                    } else {
                        let denom = max(1, totalUp &+ totalDown)
                        ForEach(appSlices.prefix(8)) { slice in
                            HStack(spacing: 8) {
                                Image(nsImage: AppResolver.shared.icon(rawName: slice.process, bundleId: slice.bundleId, path: ""))
                                    .resizable()
                                    .frame(width: 15, height: 15)
                                Text(verbatim: slice.displayName)
                                    .font(DS.Typography.secondaryMedium)
                                    .lineLimit(1)
                                Spacer()
                                Text(verbatim: "↑\(Fmt.bytes(slice.wanUp))")
                                    .font(DS.Typography.monoCaption)
                                    .foregroundStyle(DS.Colors.upload)
                                Text(verbatim: "↓\(Fmt.bytes(slice.wanDown))")
                                    .font(DS.Typography.monoCaption)
                                    .foregroundStyle(DS.Colors.download)
                                let pct = Int((Double(slice.wanUp &+ slice.wanDown) / Double(denom) * 100.0).rounded())
                                Text(verbatim: "\(pct)%")
                                    .font(DS.Typography.monoCaption)
                                    .foregroundStyle(.tertiary)
                                    .frame(width: 30, alignment: .trailing)
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity)
        }
    }

    private func reloadData(flushFirst: Bool) {
        let loc = appState.locationFilter
        let target = cleanDomain
        let range = rangeTimestamps
        let runQuery: @MainActor @Sendable () -> Void = {
            appState.db.queryDestinationHourlySeriesAsync(
                domainPattern: target,
                from: range.start,
                to: range.end,
                locationFilter: loc
            ) { pts, apps in
                hourlyPoints = pts
                appSlices = apps
                isLoading = false
            }
        }
        if flushFirst {
            appState.collector.flushPendingAsync { runQuery() }
        } else {
            runQuery()
        }
    }
}
