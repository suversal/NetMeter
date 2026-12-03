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
        guard let id = selectedDestID else { return filteredRows.first }
        return filteredRows.first(where: { $0.id == id }) ?? filteredRows.first
    }

    private var selectedGroup: AggregatedGroupRow? {
        guard let id = selectedGroupID else { return aggregatedGroups.first }
        return aggregatedGroups.first(where: { $0.id == id }) ?? aggregatedGroups.first
    }

    var body: some View {
        DSInspectorSplitView(isPresented: $showInspector, inspectorWidth: 236) {
            VStack(spacing: 0) {
                filterSubbar
                Divider().opacity(0.45)
                introGuideBanner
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
    }

    private var domainTable: some View {
        Table(filteredRows, selection: $selectedDestID, sortOrder: $sortOrder) {
            TableColumn("远端域名 / 网段", value: \.destKey) { row in
                let cleanKey = DestinationAnalyzer.cleanDisplayKey(row.destKey)
                let shownKey = displayDestKey(row.destKey)
                let geo = appState.diagnostics.cachedGeoBadge(for: row.destKey)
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
                .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
                .clipped()
            }
            .width(min: 136, ideal: 158, max: 300)

            TableColumn("归属地 / 服务", value: \.serviceName) { row in
                let cleanKey = DestinationAnalyzer.cleanDisplayKey(row.destKey)
                HStack(spacing: 5) {
                    if let geo = appState.diagnostics.cachedGeoBadge(for: row.destKey), !geo.shortLabel.isEmpty {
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
                .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
                .clipped()
            }
            .width(min: 118, ideal: 134, max: 220)

            TableColumn("公网 ↑", value: \.wanUp) { row in
                DSTableBytesText(bytes: row.wanUp, color: DS.Colors.upload)
                    .frame(maxWidth: .infinity, minHeight: 32, alignment: .trailing)
            }
            .width(min: 66, ideal: 74, max: 110)

            TableColumn("公网 ↓", value: \.wanDown) { row in
                DSTableBytesText(bytes: row.wanDown, color: DS.Colors.download, weight: .medium)
                    .frame(maxWidth: .infinity, minHeight: 32, alignment: .trailing)
            }
            .width(min: 66, ideal: 74, max: 110)

            TableColumn("关联应用") { row in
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
                    .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
                    .clipped()
                } else {
                    Text("—").font(DS.Typography.secondary).foregroundStyle(.quaternary).frame(minHeight: 32)
                }
            }
            .width(min: 88, ideal: 104, max: 175)

            TableColumn("最近活跃", value: \.lastSeenTs) { row in
                Text(verbatim: Fmt.compactRecentTime(row.lastSeenTs))
                    .font(.system(size: 11, weight: .regular, design: .rounded))
                    .monospacedDigit()
                    .lineLimit(1)
                    .foregroundStyle(.secondary)
                    .padding(.trailing, 4)
                    .frame(maxWidth: .infinity, minHeight: 32, alignment: .trailing)
            }
            .width(min: 82, ideal: 88, max: 116)
        }
    }

    private var groupedDimensionTable: some View {
        Table(aggregatedGroups, selection: $selectedGroupID) {
            TableColumn(groupDimension == .country ? "国家 / 地区归属" : "服务品牌分组") { grp in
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
                .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
                .clipped()
            }
            .width(min: 180, ideal: 235, max: 340)

            TableColumn("公网 ↑") { grp in
                DSTableBytesText(bytes: grp.wanUp, color: DS.Colors.upload)
                    .frame(maxWidth: .infinity, minHeight: 36, alignment: .trailing)
            }
            .width(min: 75, ideal: 90, max: 130)

            TableColumn("公网 ↓") { grp in
                DSTableBytesText(bytes: grp.wanDown, color: DS.Colors.download, weight: .medium)
                    .frame(maxWidth: .infinity, minHeight: 36, alignment: .trailing)
            }
            .width(min: 75, ideal: 90, max: 130)

            TableColumn("主要应用") { grp in
                if let first = grp.apps.first {
                    HStack(spacing: 5) {
                        Image(nsImage: AppResolver.shared.icon(rawName: first.process, bundleId: first.bundleId, path: ""))
                            .resizable()
                            .frame(width: 16, height: 16)
                        Text(verbatim: grp.apps.count > 1 ? "\(first.displayName) 等 \(grp.apps.count) 项" : first.displayName)
                            .font(DS.Typography.secondary)
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
                    .clipped()
                } else {
                    Text("—").font(DS.Typography.secondary).foregroundStyle(.quaternary)
                }
            }
            .width(min: 130, ideal: 165, max: 240)
        }
    }

    private var filterSubbar: some View {
        HStack(spacing: DS.Space.sm) {
            DSSegmentedControl(
                selection: $groupDimension,
                options: GroupDimension.allCases.map { DSSegmentedOption($0, $0.rawValue) }
            )

            Divider().frame(height: 16)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(ChannelFilter.allCases) { f in
                        DSFilterPill(
                            title: f.rawValue,
                            isSelected: channelFilter == f
                        ) {
                            channelFilter = f
                        }
                        .focusEffectDisabled()
                    }
                }
            }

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
        .frame(height: 42)
    }

    private var introGuideBanner: some View {
        HStack(spacing: 7) {
            Image(systemName: "globe.asia.australia.fill")
                .font(.system(size: 11.5))
                .foregroundStyle(DS.Colors.download)
            Text("查看本机流量都发往了哪些网站域名、云服务品牌（如 GitHub、Anthropic、iCloud）与国家/地区；点击任意行可在右侧反查发起连接的应用。")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: 4)
            Text(verbatim: "共 \(filteredRows.count) 个目标")
                .font(DS.Typography.monoCaption)
                .monospacedDigit()
                .foregroundStyle(.tertiary)
                .fixedSize()
        }
        .padding(.horizontal, DS.Space.md)
        .frame(height: 30)
        .background(DS.Colors.subtleFill(colorScheme).opacity(0.35))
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
                            Spacer(minLength: 2)
                            Button {
                                appState.inspectTargetInIPAudit(cleanDestKey)
                            } label: {
                                Label("IP深查", systemImage: "bolt.shield")
                                    .font(.system(size: 10.5, weight: .semibold))
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                            .dsPointingHand()
                            .fixedSize()
                            .dsTooltip("在 IP 体检中心深查该目标的真伪家宽、BGP 上游线路与黑名单信誉", id: "dest_deep_ip_audit")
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
                            .frame(width: max(4, geo.size.width * (Double(slice.wanUp &+ slice.wanDown) / Double(denom))))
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
        let range = activeRangeTimestamps
        let loc = appState.locationFilter

        let queryBlock: @MainActor @Sendable () -> Void = {
            appState.db.queryDestinationsAsync(
                from: range.start,
                to: range.end,
                locationFilter: loc
            ) { fetched in
                rows = fetched
                recomputeVisibleData()
                isLoading = false
                if selectedDestID == nil {
                    selectedDestID = fetched.first?.id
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
