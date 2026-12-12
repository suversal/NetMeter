import AppKit
import Charts
import SwiftUI

/// B4 应用流量明细页：统一 44pt 行高、主行 24pt 图标、子行缩进 24pt + 18pt 图标、分类标签、空闲时上传、迷你趋势、可收起 .inspector 与 A10 快捷操作
struct AppsPageView: View {
    @ObservedObject var appState: AppState
    @Environment(\.colorScheme) private var colorScheme

    private enum AppListMode: String, CaseIterable, Identifiable {
        case mergedRealApps = "真实应用"
        case proxyHierarchy = "代理层级"
        var id: String { rawValue }
    }

    @State private var listMode: AppListMode = .mergedRealApps
    @State private var selectedCategoryFilter: AppCategory? = nil

    @State private var allRows: [AppUsageRow]
    @State private var proxyAttrRows: [ProxyAttributionRow] = []
    @State private var topLevelSortedRows: [AppUsageRow]
    @State private var displayedRows: [AppUsageRow]
    @State private var proxyHasKidsSet: Set<String> = []
    @State private var expandedProxyProcesses: Set<String> = ["verge-mihomo", "mihomo", "clash", "clash-meta", "sing-box", "xray", "v2ray"]
    @State private var selectedRowID: AppUsageRow.ID? = nil
    @State private var showInspector: Bool
    @State private var userToggledInspector: Bool = false
    @State private var isLoading: Bool
    @State private var showTerminateConfirm: Bool = false
    @State private var actionFeedbackMessage: String? = nil

    @State private var sortOrder: [KeyPathComparator<AppUsageRow>] = [
        .init(\.wanUp, order: .reverse)
    ]
    @State private var detailSeries: [(label: String, wanUp: UInt64, wanDown: UInt64, lanUp: UInt64)]
    private let initialHoveredDetailIndex: Int?

    init(
        appState: AppState,
        initialRows: [AppUsageRow] = [],
        initialDetailSeries: [(label: String, wanUp: UInt64, wanDown: UInt64, lanUp: UInt64)] = [],
        initialHoveredDetailIndex: Int? = nil
    ) {
        self.appState = appState
        self.initialHoveredDetailIndex = initialHoveredDetailIndex
        _showInspector = State(initialValue: appState.dashboardWindowWidth >= 1100 || initialHoveredDetailIndex != nil)
        _isLoading = State(initialValue: initialRows.isEmpty)
        _allRows = State(initialValue: initialRows)
        _topLevelSortedRows = State(initialValue: initialRows)
        _displayedRows = State(initialValue: initialRows)
        _detailSeries = State(initialValue: initialDetailSeries)
    }

    private var activeRangeTimestamps: (start: Int, end: Int, isHourly: Bool) {
        let now = Date()
        let cal = Calendar.current
        switch appState.sharedTimeRange {
        case .today:
            return (TimeBucket.startOfDay(now), TimeBucket.endOfDay(now), true)
        case .yesterday:
            let y = cal.date(byAdding: .day, value: -1, to: now) ?? now
            return (TimeBucket.startOfDay(y), TimeBucket.endOfDay(y), true)
        case .last7Days:
            let s = cal.date(byAdding: .day, value: -6, to: cal.startOfDay(for: now)) ?? now
            return (TimeBucket.startOfDay(s), TimeBucket.endOfDay(now), false)
        case .last30Days:
            let s = cal.date(byAdding: .day, value: -29, to: cal.startOfDay(for: now)) ?? now
            return (TimeBucket.startOfDay(s), TimeBucket.endOfDay(now), false)
        case .billingCycle:
            let cyc = TimeBucket.billingCycleRange(now: now, startDay: appState.settings.billingStartDay)
            return (Int(cyc.start.timeIntervalSince1970), Int(cyc.end.timeIntervalSince1970), false)
        case .custom:
            let s = min(appState.sharedCustomStart, appState.sharedCustomEnd)
            let e = max(appState.sharedCustomStart, appState.sharedCustomEnd)
            let sameDay = cal.isDate(s, inSameDayAs: e)
            return (TimeBucket.startOfDay(s), TimeBucket.endOfDay(e), sameDay)
        }
    }

    private func proxyChildren(for proxyProc: String, parentRow: AppUsageRow) -> [AppUsageRow] {
        let items = proxyAttrRows.filter { $0.proxyProcess == proxyProc && ($0.estWanUp > 0 || $0.estWanDown > 0) }
        guard !items.isEmpty else { return [] }

        var children: [AppUsageRow] = items.map { attr in
            let isDirectSelf = (attr.appProcess == "__proxy_direct__")
            let disp = isDirectSelf ? "代理自身直连" : attr.displayName
            let cat: AppCategory = isDirectSelf
                ? .proxyVPN
                : AppCategoryCatalog.classify(
                    process: attr.appProcess,
                    displayName: disp,
                    bundleId: attr.bundleId,
                    overrides: appState.settings.appCategoryOverrides
                )
            return AppUsageRow(
                process: attr.appProcess,
                displayName: disp,
                bundleId: attr.bundleId,
                path: attr.path,
                category: cat,
                wanUp: attr.estWanUp,
                wanDown: attr.estWanDown,
                lanUp: 0,
                lanDown: 0,
                idleWanUp: attr.estIdleWanUp,
                trendSparkline: attr.trendSparkline,
                isProxiedEstimate: !isDirectSelf,
                parentProxyProcess: proxyProc
            )
        }

        let attrUpSum = items.reduce(UInt64(0)) { $0 &+ $1.estWanUp }
        let attrDownSum = items.reduce(UInt64(0)) { $0 &+ $1.estWanDown }
        let remUp = parentRow.wanUp > attrUpSum ? (parentRow.wanUp - attrUpSum) : 0
        let remDown = parentRow.wanDown > attrDownSum ? (parentRow.wanDown - attrDownSum) : 0
        if remUp > 65_536 || remDown > 65_536 {
            children.append(AppUsageRow(
                process: "__unattributed_history__",
                displayName: "未归因历史累计",
                bundleId: "",
                path: "",
                category: .proxyVPN,
                wanUp: remUp,
                wanDown: remDown,
                lanUp: 0,
                lanDown: 0,
                idleWanUp: 0,
                isProxiedEstimate: false,
                isUnattributedHistory: true,
                parentProxyProcess: proxyProc
            ))
        }
        return children.sorted { ($0.wanUp &+ $0.wanDown) > ($1.wanUp &+ $1.wanDown) }
    }

    private func recomputeDisplayedRows() {
        let q = appState.sharedSearchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        if listMode == .mergedRealApps {
            proxyHasKidsSet = []
            var list = ProxyAttributionEngine.merge(
                rawProcs: allRows,
                proxyAttrs: proxyAttrRows,
                overrides: appState.settings.appCategoryOverrides
            ).allActive

            if let cat = selectedCategoryFilter {
                list = list.filter { $0.category == cat }
            }
            if !q.isEmpty {
                list = list.filter { row in
                    row.displayName.lowercased().contains(q)
                        || row.process.lowercased().contains(q)
                        || row.bundleId.lowercased().contains(q)
                        || row.memberProcesses.contains { $0.lowercased().contains(q) }
                }
            }
            let sorted = list.sorted(using: sortOrder)
            topLevelSortedRows = sorted
            displayedRows = sorted
            return
        }

        var kidsByProxy: [String: [AppUsageRow]] = [:]
        var hasKids = Set<String>()
        for r in allRows where ProxyDetector.isProxyCore(r.process) {
            let kids = proxyChildren(for: r.process, parentRow: r)
            if !kids.isEmpty {
                kidsByProxy[r.process] = kids
                hasKids.insert(r.process)
            }
        }
        proxyHasKidsSet = hasKids

        var list = allRows
        if let cat = selectedCategoryFilter {
            list = list.filter { row in
                if row.category == cat { return true }
                if let kids = kidsByProxy[row.process] {
                    return kids.contains { $0.category == cat }
                }
                return false
            }
        }

        if !q.isEmpty {
            list = list.filter { row in
                let directMatch = row.displayName.lowercased().contains(q)
                    || row.process.lowercased().contains(q)
                    || row.bundleId.lowercased().contains(q)
                if directMatch { return true }
                if ProxyDetector.isProxyCore(row.process) {
                    return proxyAttrRows.contains {
                        $0.proxyProcess == row.process && (
                            $0.displayName.lowercased().contains(q) || $0.appProcess.lowercased().contains(q)
                        )
                    }
                }
                return false
            }
        }

        let sortedTop = list.sorted(using: sortOrder)
        topLevelSortedRows = sortedTop

        var result: [AppUsageRow] = []
        result.reserveCapacity(sortedTop.count + 16)
        for row in sortedTop {
            result.append(row)
            if expandedProxyProcesses.contains(row.process), var kids = kidsByProxy[row.process] {
                if let cat = selectedCategoryFilter, row.category != cat {
                    kids = kids.filter { $0.category == cat }
                }
                result.append(contentsOf: kids)
            }
        }
        displayedRows = result
    }

    private var selectedRow: AppUsageRow? {
        guard let id = selectedRowID else { return topLevelSortedRows.first }
        if let hit = displayedRows.first(where: { $0.id == id }) {
            return hit
        }
        return topLevelSortedRows.first
    }

    var body: some View {
        DSInspectorSplitView(isPresented: $showInspector, inspectorWidth: 236) {
            VStack(spacing: 0) {
                categoryFilterBar
                if appState.sharedTimeRange == .custom {
                    Divider().opacity(0.5)
                    customDateSubbar
                }
                Divider()

                if isLoading && allRows.isEmpty {
                    VStack(spacing: DS.Space.sm) {
                        ForEach(0..<6, id: \.self) { _ in
                            DSSkeletonBar(height: 38)
                        }
                    }
                    .padding(DS.Space.lg)
                    .frame(maxHeight: .infinity, alignment: .top)
                } else if displayedRows.isEmpty {
                    DSEmptyStateView(
                        symbol: "square.stack.3d.up",
                        title: "暂无应用流量记录",
                        message: "当前筛选条件下未记录到应用流量。可切换分类或调整右上角时间范围查看历史记录。",
                        actionTitle: (selectedCategoryFilter != nil || !appState.sharedSearchText.isEmpty) ? "清除筛选" : nil,
                        action: (selectedCategoryFilter != nil || !appState.sharedSearchText.isEmpty) ? {
                            selectedCategoryFilter = nil
                            appState.sharedSearchText = ""
                        } : nil
                    )
                    .frame(maxHeight: .infinity)
                } else {
                    tablePane
                        .environment(\.defaultMinListRowHeight, 44)
                }
            }
        } inspector: {
            inspectorPane
                .foregroundStyle(DS.Colors.primaryText(colorScheme))
        }
        .confirmationDialog(
            "确认退出「\(selectedRow?.displayName ?? "")」？",
            isPresented: $showTerminateConfirm,
            titleVisibility: .visible
        ) {
            Button("退出应用", role: .destructive) {
                terminateSelectedApplication()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将请求该应用正常保存数据并退出。")
        }
        .onAppear {
            if !userToggledInspector && initialHoveredDetailIndex == nil {
                showInspector = appState.dashboardWindowWidth >= 1100
            }
            if allRows.isEmpty {
                reloadAppRows(flushFirst: false)
            } else {
                isLoading = false
                recomputeDisplayedRows()
            }
            if let focus = appState.focusedAppProcess {
                focusTargetProcess(focus)
                appState.focusedAppProcess = nil
            }
        }
        .onChange(of: appState.dashboardWindowWidth) { _, newW in
            if !userToggledInspector && initialHoveredDetailIndex == nil {
                showInspector = newW >= 1100
            }
        }
        .onChange(of: listMode) { _, _ in
            recomputeDisplayedRows()
            if selectedRowID == nil || !displayedRows.contains(where: { $0.id == selectedRowID }) {
                selectedRowID = topLevelSortedRows.first?.id
            }
            reloadDetailSeries()
        }
        .onChange(of: selectedCategoryFilter) { _, _ in recomputeDisplayedRows() }
        .onChange(of: expandedProxyProcesses) { _, _ in recomputeDisplayedRows() }
        .onChange(of: sortOrder) { _, _ in recomputeDisplayedRows() }
        .onChange(of: appState.sharedSearchText) { _, _ in recomputeDisplayedRows() }
        .onChange(of: appState.focusedAppProcess) { _, newVal in
            if let newVal {
                focusTargetProcess(newVal)
                appState.focusedAppProcess = nil
                reloadDetailSeries()
            }
        }
        .onChange(of: appState.sharedTimeRange) { _, _ in reloadAppRows(flushFirst: true) }
        .onChange(of: appState.settings.selectedLocationFilterKey) { _, _ in reloadAppRows(flushFirst: false) }
        .onChange(of: appState.settings.appCategoryOverrides) { _, _ in reloadAppRows(flushFirst: false) }
        .onChange(of: appState.sharedCustomStart) { _, _ in if appState.sharedTimeRange == .custom { reloadAppRows(flushFirst: false) } }
        .onChange(of: appState.sharedCustomEnd) { _, _ in if appState.sharedTimeRange == .custom { reloadAppRows(flushFirst: false) } }
        .onChange(of: selectedRowID) { _, _ in
            actionFeedbackMessage = nil
            reloadDetailSeries()
        }
        .onChange(of: appState.dbFlushGeneration) { _, _ in
            if appState.sharedTimeRange == .today || appState.sharedTimeRange == .last7Days || appState.sharedTimeRange == .last30Days || appState.sharedTimeRange == .billingCycle {
                reloadAppRows(flushFirst: false)
            }
        }
    }

    private func focusTargetProcess(_ proc: String) {
        if listMode == .mergedRealApps {
            let merged = ProxyAttributionEngine.merge(
                rawProcs: allRows,
                proxyAttrs: proxyAttrRows,
                overrides: appState.settings.appCategoryOverrides
            ).allActive
            if let hit = merged.first(where: { $0.process == proc || $0.memberProcesses.contains(proc) || $0.displayName == proc }) {
                selectedRowID = hit.id
                if !showInspector { showInspector = true }
                return
            }
        }
        if let hit = allRows.first(where: { $0.process == proc || $0.memberProcesses.contains(proc) || $0.displayName == proc }) {
            selectedRowID = hit.id
        } else if let attr = proxyAttrRows.first(where: { $0.appProcess == proc || $0.displayName == proc }) {
            expandedProxyProcesses.insert(attr.proxyProcess)
            recomputeDisplayedRows()
            selectedRowID = "proxy_child::\(attr.proxyProcess)::\(attr.mergeKey)"
        }
        if !showInspector { showInspector = true }
    }

    // MARK: - A5 顶部分类筛选胶囊栏

    private var categoryFilterBar: some View {
        HStack(spacing: DS.Space.xs) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 5) {
                    categoryPill(title: "全部", symbol: "square.grid.2x2", tint: DS.Colors.download, isSelected: selectedCategoryFilter == nil) {
                        selectedCategoryFilter = nil
                    }
                    ForEach(AppCategory.allCases) { cat in
                        categoryPill(title: cat.rawValue, symbol: cat.symbol, tint: cat.tint, isSelected: selectedCategoryFilter == cat) {
                            selectedCategoryFilter = (selectedCategoryFilter == cat) ? nil : cat
                        }
                    }
                }
                .padding(.vertical, 2)
                .padding(.trailing, 14)
            }
            .mask(
                HStack(spacing: 0) {
                    Color.black
                    LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
                        .frame(width: 18)
                }
            )

            DSSegmentedControl(
                selection: $listMode,
                options: AppListMode.allCases.map { DSSegmentedOption($0, $0.rawValue) },
                height: 24,
                fontSize: 10.5,
                horizontalPadding: 7
            )
            .fixedSize()
            .dsTooltip("切换「真实应用归并（与概览/流量报告一致）」或「代理内核树状展开」视图", id: "apps_view_mode", preferredEdge: .bottom)

            Text(verbatim: "\(topLevelSortedRows.count) 项")
                .font(DS.Typography.secondary)
                .monospacedDigit()
                .lineLimit(1)
                .foregroundStyle(.secondary)
                .fixedSize()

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
            .accessibilityLabel(showInspector ? "收起应用详情栏" : "展开应用详情栏")
            .dsTooltip(showInspector ? "收起详情栏" : "展开详情栏", id: "apps_inspector_toggle", preferredEdge: .bottom)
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

    private func categoryPill(title: String, symbol: String, tint: Color, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 3.5) {
                Image(systemName: symbol)
                    .font(.system(size: 9.5, weight: .semibold))
                Text(verbatim: title)
                    .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                    .fixedSize()
            }
            .foregroundStyle(isSelected ? tint : Color.secondary)
            .padding(.horizontal, 8)
            .frame(height: 26)
            .background(
                isSelected ? tint.opacity(colorScheme == .dark ? 0.18 : 0.13) : DS.Colors.subtleFill(colorScheme),
                in: Capsule()
            )
            .overlay(
                Capsule().strokeBorder(isSelected ? tint.opacity(0.36) : DS.Colors.cardBorder(colorScheme), lineWidth: 0.8)
            )
        }
        .buttonStyle(.plain)
        .dsPointingHand()
        .focusEffectDisabled()
    }

    // MARK: - B4 标准 7 列表格（行高 44，主行图标 24，子行缩进 24 + 图标 18，数值列分层排版）

    private var tablePane: some View {
        Table(displayedRows, selection: $selectedRowID, sortOrder: $sortOrder) {
            TableColumn("应用", value: \.displayName) { row in
                appNameCell(row)
                    .frame(maxWidth: .infinity, minHeight: 38, alignment: .leading)
                    .clipped()
            }
            .width(min: 140, ideal: 164, max: 310)

            TableColumn("分类") { row in
                DSCategoryBadge(category: row.category)
                    .frame(maxWidth: .infinity, minHeight: 38, alignment: .leading)
                    .clipped()
            }
            .width(min: 94, ideal: 100, max: 124)

            TableColumn("公网 ↑", value: \.wanUp) { row in
                HStack(alignment: .firstTextBaseline, spacing: 1) {
                    if row.isProxyBreakdownChild && row.wanUp > 0 {
                        Text("≈")
                            .font(.system(size: 10, weight: .regular))
                            .foregroundStyle(.secondary)
                    }
                    DSTableBytesText(
                        bytes: row.wanUp,
                        color: row.isProxyBreakdownChild ? DS.Colors.upload.opacity(0.84) : DS.Colors.upload,
                        weight: row.isProxyBreakdownChild ? .medium : .semibold
                    )
                }
                .frame(maxWidth: .infinity, minHeight: 38, alignment: .trailing)
            }
            .width(min: 62, ideal: 70, max: 108)

            TableColumn("公网 ↓", value: \.wanDown) { row in
                HStack(alignment: .firstTextBaseline, spacing: 1) {
                    if row.isProxyBreakdownChild && row.wanDown > 0 {
                        Text("≈")
                            .font(.system(size: 10, weight: .regular))
                            .foregroundStyle(.secondary)
                    }
                    DSTableBytesText(
                        bytes: row.wanDown,
                        color: row.isProxyBreakdownChild ? DS.Colors.download.opacity(0.84) : DS.Colors.download,
                        weight: .medium
                    )
                }
                .frame(maxWidth: .infinity, minHeight: 38, alignment: .trailing)
            }
            .width(min: 62, ideal: 70, max: 108)

            TableColumn("空闲 ↑", value: \.idleWanUp) { row in
                HStack(alignment: .firstTextBaseline, spacing: 1) {
                    if row.isProxyBreakdownChild && row.idleWanUp > 0 {
                        Text("≈")
                            .font(.system(size: 10, weight: .regular))
                            .foregroundStyle(.secondary)
                    }
                    DSTableBytesText(bytes: row.idleWanUp, color: DS.Colors.statusNotice, weight: .medium)
                }
                .frame(maxWidth: .infinity, minHeight: 38, alignment: .trailing)
            }
            .width(min: 58, ideal: 66, max: 102)

            TableColumn("局域网", value: \.lanTotal) { row in
                if row.isProxyBreakdownChild {
                    Text("—")
                        .font(.system(size: 11.5, design: .rounded))
                        .foregroundStyle(.quaternary)
                        .frame(maxWidth: .infinity, minHeight: 38, alignment: .trailing)
                } else {
                    DSTableBytesText(bytes: row.lanTotal, color: DS.Colors.lan, weight: .medium)
                        .frame(maxWidth: .infinity, minHeight: 38, alignment: .trailing)
                }
            }
            .width(min: 58, ideal: 66, max: 104)

            TableColumn("趋势") { row in
                rowSparklineCell(row)
                    .padding(.trailing, 4)
                    .frame(height: 38)
            }
            .width(min: 44, ideal: 48, max: 76)
        }
        .scrollContentBackground(.hidden)
        .alternatingRowBackgrounds(colorScheme == .dark ? .disabled : .enabled)
        .dsAuroraTableStyle(selectionKey: selectedRowID, colorScheme: colorScheme)
    }

    @ViewBuilder
    private func appNameCell(_ row: AppUsageRow) -> some View {
        if row.isProxyBreakdownChild {
            HStack(spacing: 6) {
                Spacer().frame(width: 22)
                Image(nsImage: AppResolver.shared.icon(rawName: row.process, bundleId: row.bundleId, path: row.path))
                    .resizable()
                    .frame(width: 18, height: 18)
                Text(verbatim: row.displayName)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if appState.firstSeenUploadAppNames.contains(row.displayName) {
                    firstSeenBadge
                        .fixedSize()
                }
                if row.isProxiedEstimate && !row.isUnattributedHistory {
                    Text("经代理")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(DS.Colors.download)
                        .lineLimit(1)
                        .padding(.horizontal, 4.5)
                        .padding(.vertical, 1)
                        .background(DS.Colors.download.opacity(0.13), in: Capsule())
                        .fixedSize()
                }
            }
        } else {
            let hasKids = proxyHasKidsSet.contains(row.process)
            HStack(spacing: 7) {
                if hasKids {
                    Button {
                        if expandedProxyProcesses.contains(row.process) {
                            expandedProxyProcesses.remove(row.process)
                        } else {
                            expandedProxyProcesses.insert(row.process)
                        }
                    } label: {
                        Image(systemName: expandedProxyProcesses.contains(row.process) ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9.5, weight: .bold))
                            .foregroundStyle(.secondary)
                            .frame(width: 11, height: 16)
                    }
                    .buttonStyle(.plain)
                    .dsPointingHand()
                }

                Image(nsImage: AppResolver.shared.icon(rawName: row.process, bundleId: row.bundleId, path: row.path))
                    .resizable()
                    .frame(width: 24, height: 24)

                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 5) {
                        Text(verbatim: row.displayName)
                            .font(DS.Typography.bodyMedium)
                            .lineLimit(1)
                            .layoutPriority(1)
                        if appState.firstSeenUploadAppNames.contains(row.displayName) {
                            firstSeenBadge
                        }
                        if listMode == .mergedRealApps && row.isProxiedEstimate {
                            Text("含代理")
                                .font(.system(size: 8.5, weight: .semibold))
                                .foregroundStyle(DS.Colors.download)
                                .lineLimit(1)
                                .padding(.horizontal, 4.5)
                                .padding(.vertical, 1)
                                .background(DS.Colors.download.opacity(0.13), in: Capsule())
                                .fixedSize()
                        }
                    }
                    let subProc = row.memberProcesses.joined(separator: ", ")
                    if row.displayName != subProc {
                        Text(verbatim: subProc)
                            .font(.system(size: 9.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
        }
    }

    private var firstSeenBadge: some View {
        Text("新活跃")
            .font(.system(size: 8.5, weight: .semibold))
            .foregroundStyle(DS.Colors.statusNotice)
            .lineLimit(1)
            .padding(.horizontal, 4.5)
            .padding(.vertical, 1)
            .background(DS.Colors.statusNotice.opacity(0.14), in: Capsule())
    }

    @ViewBuilder
    private func rowSparklineCell(_ row: AppUsageRow) -> some View {
        let vals = row.trendSparkline
        if vals.isEmpty || vals.allSatisfy({ $0 == 0 }) {
            Capsule()
                .fill(Color.primary.opacity(0.06))
                .frame(height: 2)
                .frame(height: 20)
                .allowsHitTesting(false)
        } else {
            let strokeColor = row.wanUp > 0 ? DS.Colors.upload : (row.wanDown > 0 ? DS.Colors.download : DS.Colors.lan)
            Canvas { ctx, size in
                let maxVal = max(1.0, vals.max() ?? 1.0)
                let n = vals.count
                let w = size.width
                let h = max(4.0, size.height - 3.5)
                let topPad: CGFloat = 2.0
                var pts: [CGPoint] = []
                pts.reserveCapacity(n)
                for (i, v) in vals.enumerated() {
                    let x = n > 1 ? (w * CGFloat(i) / CGFloat(n - 1)) : (w * 0.5)
                    let yNorm = CGFloat(min(1.0, max(0.0, v / maxVal)))
                    let y = topPad + h * (1.0 - yNorm)
                    pts.append(CGPoint(x: x, y: y))
                }
                guard let first = pts.first, let last = pts.last else { return }
                var linePath = Path()
                linePath.move(to: first)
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
                areaPath.addLine(to: CGPoint(x: last.x, y: size.height))
                areaPath.addLine(to: CGPoint(x: first.x, y: size.height))
                areaPath.closeSubpath()
                ctx.fill(
                    areaPath,
                    with: .linearGradient(
                        Gradient(colors: [strokeColor.opacity(0.26), strokeColor.opacity(0.01)]),
                        startPoint: CGPoint(x: 0, y: 0),
                        endPoint: CGPoint(x: 0, y: size.height)
                    )
                )
                ctx.stroke(linePath, with: .color(strokeColor), style: StrokeStyle(lineWidth: 1.4, lineCap: .round, lineJoin: .round))
            }
            .frame(height: 20)
            .allowsHitTesting(false)
        }
    }

    // MARK: - B4 & A10 右侧可收起 Inspector（含手动分类调整、在活动监视器中显示、退出该应用二次确认）

    private var inspectorPane: some View {
        ScrollView {
            if let app = selectedRow {
                VStack(alignment: .leading, spacing: DS.Space.md) {
                    // 应用头部
                    HStack(alignment: .top, spacing: DS.Space.sm) {
                        Image(nsImage: AppResolver.shared.icon(rawName: app.process, bundleId: app.bundleId, path: app.path))
                            .resizable()
                            .frame(width: 36, height: 36)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(verbatim: app.displayName)
                                .font(.system(size: 14, weight: .bold))
                                .fixedSize(horizontal: false, vertical: true)
                            if app.isProxyBreakdownChild {
                                Text("经代理流量比例估算（不重复计入总计）")
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(DS.Colors.download)
                            } else {
                                Text(verbatim: app.bundleId.isEmpty ? app.process : "\(app.process) · \(app.bundleId)")
                                    .font(DS.Typography.monoCaption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                        }
                    }

                    // A5 应用分类标签与手动修改菜单
                    if !app.isUnattributedHistory {
                        HStack {
                            Text("所属分类")
                                .font(DS.Typography.secondaryMedium)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Menu {
                                Button("恢复自动识别") {
                                    appState.setCategoryOverride(for: app, category: nil)
                                }
                                Divider()
                                ForEach(AppCategory.allCases) { cat in
                                    Button {
                                        appState.setCategoryOverride(for: app, category: cat)
                                    } label: {
                                        if app.category == cat {
                                            Label(cat.rawValue, systemImage: "checkmark")
                                        } else {
                                            Label(cat.rawValue, systemImage: cat.symbol)
                                        }
                                    }
                                }
                            } label: {
                                HStack(spacing: 4) {
                                    DSCategoryBadge(category: app.category)
                                    Image(systemName: "chevron.up.chevron.down")
                                        .font(.system(size: 8.5, weight: .semibold))
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .menuStyle(.borderlessButton)
                            .buttonStyle(.plain)
                            .dsPointingHand()
                            .fixedSize()
                        }
                    }

                    // A10 快捷操作按钮：在活动监视器中显示 + 退出该应用（二次确认）
                    if !app.isUnattributedHistory {
                        let runningTarget = findRunningApplication(for: app)
                        HStack(spacing: DS.Space.xs) {
                            Button {
                                openInActivityMonitor(processName: app.process)
                            } label: {
                                Label("活动监视器", systemImage: "waveform.path.ecg.rectangle")
                                    .font(.system(size: 11, weight: .medium))
                                    .lineLimit(1)
                                    .foregroundStyle(DS.Colors.primaryText(colorScheme))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 5)
                                    .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
                                    .overlay(RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous).strokeBorder(DS.Colors.cardBorder(colorScheme), lineWidth: 1))
                            }
                            .buttonStyle(.plain)
                            .dsPointingHand()

                            Button {
                                showTerminateConfirm = true
                            } label: {
                                Label("退出应用", systemImage: "xmark.octagon")
                                    .font(.system(size: 11, weight: .medium))
                                    .lineLimit(1)
                                    .foregroundStyle(runningTarget == nil ? DS.Colors.secondaryText(colorScheme) : DS.Colors.statusAnomaly)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(
                                        (runningTarget == nil ? DS.Colors.subtleFill(colorScheme) : DS.Colors.statusAnomaly.opacity(0.12)),
                                        in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
                                    )
                                    .overlay(RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous).strokeBorder(DS.Colors.cardBorder(colorScheme), lineWidth: 1))
                            }
                            .buttonStyle(.plain)
                            .dsPointingHand(runningTarget != nil)
                            .disabled(runningTarget == nil)
                            .dsTooltip(runningTarget == nil ? "当前未检测到可退出的用户态应用实例" : "请求 \(app.displayName) 正常退出", id: "apps_quit_btn")
                        }

                        if let msg = actionFeedbackMessage {
                            Text(verbatim: msg)
                                .font(DS.Typography.secondary)
                                .foregroundStyle(DS.Colors.download)
                        }
                    }

                    // 四格统计摘要（含空闲时上传）
                    LazyVGrid(columns: [GridItem(.flexible(), spacing: 6), GridItem(.flexible(), spacing: 6)], spacing: 6) {
                        miniStatBox(title: app.isProxyBreakdownChild ? "估算公网↑" : "公网上传", bytes: app.wanUp, color: DS.Colors.upload)
                        miniStatBox(title: app.isProxyBreakdownChild ? "估算公网↓" : "公网下载", bytes: app.wanDown, color: DS.Colors.download)
                        miniStatBox(title: "空闲时上传", bytes: app.idleWanUp, color: app.idleWanUp > 0 ? DS.Colors.statusNotice : .secondary)
                        miniStatBox(title: "局域网↑↓", bytes: app.lanTotal, color: DS.Colors.lan)
                    }

                    // 代理核心行的子应用比例构成
                    if !app.isProxyBreakdownChild && ProxyDetector.isProxyCore(app.process) {
                        let kids = proxyChildren(for: app.process, parentRow: app)
                        Divider()
                        VStack(alignment: .leading, spacing: DS.Space.xs) {
                            HStack {
                                Text("经代理的应用")
                                    .font(.system(size: 12, weight: .semibold))
                                Spacer()
                                Text("比例估算 · 不重复计总")
                                    .font(.system(size: 9.5))
                                    .foregroundStyle(.secondary)
                            }
                            if kids.isEmpty {
                                Text("采样中：待应用通过 TUN 或本地代理端口传输后自动展示归因明细。")
                                    .font(DS.Typography.secondary)
                                    .foregroundStyle(.secondary)
                            } else {
                                let denom = max(1, app.wanUp)
                                ForEach(kids.prefix(10)) { kid in
                                    VStack(alignment: .leading, spacing: 3) {
                                        HStack(spacing: 6) {
                                            Image(nsImage: AppResolver.shared.icon(rawName: kid.process, bundleId: kid.bundleId, path: kid.path))
                                                .resizable()
                                                .frame(width: 16, height: 16)
                                            Text(verbatim: kid.displayName)
                                                .font(DS.Typography.secondaryMedium)
                                                .lineLimit(1)
                                            Spacer(minLength: 2)
                                            Text(verbatim: "↑\(Fmt.bytes(kid.wanUp))")
                                                .font(DS.Typography.monoCaption)
                                                .foregroundStyle(DS.Colors.upload)
                                        }
                                        HStack {
                                            GeometryReader { geo in
                                                ZStack(alignment: .leading) {
                                                    Capsule().fill(Color.primary.opacity(0.08))
                                                    Capsule()
                                                        .fill(DS.Colors.uploadGradient)
                                                        .frame(width: max(3, geo.size.width * min(1.0, Double(kid.wanUp) / Double(denom))))
                                                }
                                            }
                                            .frame(height: 3.5)
                                            Text(verbatim: "↓\(Fmt.bytes(kid.wanDown))")
                                                .font(DS.Typography.monoCaption)
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    .padding(6)
                                    .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                                }
                            }
                        }
                    }

                    if !app.isUnattributedHistory && app.process != "__proxy_direct__" {
                        Divider()

                        AppDetailTrendChartView(
                            detailSeries: detailSeries,
                            isHourly: activeRangeTimestamps.isHourly,
                            initialHoveredIndex: initialHoveredDetailIndex
                        )

                        Divider()

                        let memberSet = Set(app.memberProcesses)
                        let liveConns = appState.activeConnections.filter { memberSet.contains($0.process) }
                        VStack(alignment: .leading, spacing: 6) {
                            Text(verbatim: "当前活跃连接 (\(liveConns.count))")
                                .font(.system(size: 12, weight: .semibold))

                            if liveConns.isEmpty {
                                Text("当前无活跃连接")
                                    .font(DS.Typography.secondary)
                                    .foregroundStyle(.tertiary)
                                    .padding(.vertical, 4)
                            } else {
                                ForEach(liveConns.prefix(12)) { conn in
                                    let maskedRemote = Fmt.maskIP(conn.remoteAddress, masked: appState.settings.maskPublicIPs)
                                    VStack(alignment: .leading, spacing: 3) {
                                        HStack(spacing: 4) {
                                            Text(verbatim: conn.proto)
                                                .font(.system(size: 9, weight: .semibold, design: .monospaced))
                                                .padding(.horizontal, 4.5)
                                                .padding(.vertical, 1)
                                                .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 4))
                                            Text(conn.isLAN ? "局域网" : "公网")
                                                .font(.system(size: 9, weight: .semibold))
                                                .foregroundStyle(conn.isLAN ? DS.Colors.lan : DS.Colors.upload)
                                                .padding(.horizontal, 5)
                                                .padding(.vertical, 1)
                                                .background((conn.isLAN ? DS.Colors.lan : DS.Colors.upload).opacity(0.14), in: Capsule())
                                            Spacer(minLength: 2)
                                            Text(verbatim: "↑\(Fmt.menuRate(conn.upRate))")
                                                .font(DS.Typography.monoCaption)
                                                .monospacedDigit()
                                                .foregroundStyle(DS.Colors.upload)
                                        }
                                        HStack(spacing: 4) {
                                            Text(verbatim: conn.remoteAddress == "*" ? "*:* (监听/组播)" : "\(maskedRemote):\(conn.remotePort)")
                                                .font(DS.Typography.monoCaption)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                                .truncationMode(.middle)
                                            Spacer(minLength: 2)
                                            Text(verbatim: "↓\(Fmt.menuRate(conn.downRate))")
                                                .font(DS.Typography.monoCaption)
                                                .monospacedDigit()
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    .padding(6)
                                    .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                                }
                            }
                        }
                    }
                }
                .padding(DS.Space.md)
            } else {
                DSEmptyStateView(
                    symbol: "app.dashed",
                    title: "未选中应用",
                    message: "点击左侧表格中的任意应用即可查看流量趋势、活跃连接与快捷管理操作。"
                )
            }
        }
    }

    private func miniStatBox(title: String, bytes: UInt64, color: Color) -> some View {
        DSCard(padding: DS.Space.xs) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: title)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                DSMetricBytesText(bytes: bytes, size: 14.5, color: color)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: - A10 活动监视器跳转与进程安全退出

    private func openInActivityMonitor(processName: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(processName, forType: .string)
        let amURL = URL(fileURLWithPath: "/System/Applications/Utilities/Activity Monitor.app")
        NSWorkspace.shared.openApplication(at: amURL, configuration: NSWorkspace.OpenConfiguration()) { _, _ in }
        actionFeedbackMessage = "已打开活动监视器，并将进程名「\(processName)」复制到剪贴板便于直接粘贴定位。"
    }

    private func findRunningApplication(for row: AppUsageRow) -> NSRunningApplication? {
        let selfPID = ProcessInfo.processInfo.processIdentifier
        if !row.bundleId.isEmpty {
            if let hit = NSRunningApplication.runningApplications(withBundleIdentifier: row.bundleId)
                .first(where: { $0.processIdentifier != selfPID && !$0.isTerminated }) {
                return hit
            }
        }
        let targetNames = Set([row.process.lowercased(), row.displayName.lowercased()] + row.memberProcesses.map { $0.lowercased() })
        return NSWorkspace.shared.runningApplications.first { app in
            guard app.processIdentifier != selfPID, !app.isTerminated, app.activationPolicy != .prohibited else { return false }
            let exe = app.executableURL?.lastPathComponent.lowercased() ?? ""
            let loc = app.localizedName?.lowercased() ?? ""
            return (!exe.isEmpty && targetNames.contains(exe)) || (!loc.isEmpty && targetNames.contains(loc))
        }
    }

    private func terminateSelectedApplication() {
        guard let row = selectedRow, let running = findRunningApplication(for: row) else {
            actionFeedbackMessage = "未找到正在运行的应用实例。"
            return
        }
        let ok = running.terminate()
        actionFeedbackMessage = ok
            ? "已向「\(row.displayName)」发送正常退出请求。"
            : "「\(row.displayName)」拒绝或暂未响应退出请求。"
    }

    // MARK: - 数据加载

    private func reloadAppRows(flushFirst: Bool) {
        let range = activeRangeTimestamps
        let loc = appState.locationFilter
        let overrides = appState.settings.appCategoryOverrides

        let queryWork: @MainActor @Sendable () -> Void = {
            appState.db.queryAppUsageWithProxyAsync(
                from: range.start,
                to: range.end,
                locationFilter: loc,
                categoryOverrides: overrides
            ) { rows, attrs in
                allRows = rows
                proxyAttrRows = attrs
                isLoading = false
                recomputeDisplayedRows()
                if selectedRowID == nil || !displayedRows.contains(where: { $0.id == selectedRowID }) {
                    selectedRowID = topLevelSortedRows.first?.id
                }
                reloadDetailSeries()
            }
        }
        if flushFirst {
            appState.collector.flushPendingAsync { queryWork() }
        } else {
            queryWork()
        }
    }

    private func reloadDetailSeries() {
        guard let app = selectedRow, !app.isUnattributedHistory, app.process != "__proxy_direct__" else {
            detailSeries = []
            return
        }
        let procs = app.memberProcesses.isEmpty ? [app.process] : app.memberProcesses
        let range = activeRangeTimestamps
        let loc = appState.locationFilter
        let includeProxy = !ProxyDetector.isProxyCore(app.process)
        appState.db.querySingleAppHourlyAsync(
            processes: procs,
            from: range.start,
            to: range.end,
            locationFilter: loc,
            includeProxyAttribution: includeProxy,
            parentProxy: app.parentProxyProcess
        ) { hourlyMap in
            if range.isHourly {
                var items: [(String, UInt64, UInt64, UInt64)] = []
                for h in 0..<24 {
                    let ts = range.start + h * 3600
                    let b = hourlyMap[ts] ?? TrafficBucket()
                    items.append((String(format: "%02d时", h), b.wanUp, b.wanDown, b.lanUp))
                }
                detailSeries = items
            } else {
                let cal = Calendar.current
                var dayMap: [String: TrafficBucket] = [:]
                var cur = Date(timeIntervalSince1970: TimeInterval(range.start))
                let endDate = Date(timeIntervalSince1970: TimeInterval(max(range.start, range.end - 1)))
                var orderedKeys: [String] = []
                while cur <= endDate {
                    let k = Fmt.dayKeyFormatter.string(from: cur)
                    dayMap[k] = TrafficBucket()
                    orderedKeys.append(k)
                    cur = cal.date(byAdding: .day, value: 1, to: cur) ?? endDate.addingTimeInterval(86400)
                }
                for (hTs, b) in hourlyMap {
                    let k = Fmt.dayKeyFormatter.string(from: Date(timeIntervalSince1970: TimeInterval(hTs)))
                    dayMap[k, default: TrafficBucket()].add(b)
                }
                detailSeries = orderedKeys.map { k in
                    let b = dayMap[k] ?? TrafficBucket()
                    return (String(k.dropFirst(5)), b.wanUp, b.wanDown, b.lanUp)
                }
            }
        }
    }
}

/// 独立应用分时趋势图（将 120Hz 指针悬停状态局部化，避免重排左侧大表格）
private struct AppDetailTrendChartView: View {
    let detailSeries: [(label: String, wanUp: UInt64, wanDown: UInt64, lanUp: UInt64)]
    let isHourly: Bool
    @State private var hoveredDetailIndex: Int?

    init(
        detailSeries: [(label: String, wanUp: UInt64, wanDown: UInt64, lanUp: UInt64)],
        isHourly: Bool,
        initialHoveredIndex: Int? = nil
    ) {
        self.detailSeries = detailSeries
        self.isHourly = isHourly
        _hoveredDetailIndex = State(initialValue: initialHoveredIndex)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.xs) {
            Text(isHourly ? "分时流量趋势（按小时）" : "分日流量趋势（按天）")
                .font(.system(size: 12, weight: .semibold))
                .lineLimit(1)
                .frame(height: 18)

            let tickIndices: [Int] = {
                let n = detailSeries.count
                guard n > 0 else { return [] }
                if n <= 5 { return Array(0..<n) }
                if n == 24 { return [0, 6, 12, 18] }
                let step = max(1, n / 4)
                return Array(stride(from: 0, to: n - 1, by: step))
            }()

            Chart {
                ForEach(Array(detailSeries.enumerated()), id: \.offset) { idx, item in
                    BarMark(
                        x: .value("序号", idx),
                        y: .value("字节", Double(item.wanUp)),
                        width: .fixed(3.5)
                    )
                    .foregroundStyle(DS.Colors.uploadGradient)
                    .position(by: .value("类目", "公网↑"))
                    .cornerRadius(2)

                    BarMark(
                        x: .value("序号", idx),
                        y: .value("字节", Double(item.wanDown)),
                        width: .fixed(3.5)
                    )
                    .foregroundStyle(DS.Colors.downloadChartGradient)
                    .position(by: .value("类目", "公网↓"))
                    .cornerRadius(2)
                }
            }
            .chartYAxis {
                AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) { value in
                    AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5, dash: [3, 3]))
                        .foregroundStyle(DS.Colors.chartGrid)
                    AxisValueLabel {
                        if let v = value.as(Double.self) {
                            Text(verbatim: Fmt.bytes(v))
                                .font(DS.Typography.monoCaption)
                                .monospacedDigit()
                                .frame(width: 48, alignment: .trailing)
                        }
                    }
                }
            }
            .chartXAxis {
                AxisMarks(values: tickIndices) { value in
                    AxisValueLabel {
                        if let idx = value.as(Int.self), idx >= 0 && idx < detailSeries.count {
                            Text(verbatim: detailSeries[idx].label).font(.system(size: 9)).monospacedDigit()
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
                                    if hoveredDetailIndex != nil {
                                        hoveredDetailIndex = nil
                                    }
                                    return
                                }
                                switch phase {
                                case .active(let loc):
                                    var nextIdx: Int? = nil
                                    if let plotFrame = proxy.plotFrame, !detailSeries.isEmpty {
                                        let plotRect = geo[plotFrame]
                                        let x = loc.x - plotRect.origin.x
                                        if x >= -2 && x <= plotRect.width + 2,
                                           let rawIdx: Double = proxy.value(atX: min(max(0, x), plotRect.width)) {
                                            nextIdx = min(detailSeries.count - 1, max(0, Int(round(rawIdx))))
                                        }
                                    }
                                    if hoveredDetailIndex != nextIdx {
                                        hoveredDetailIndex = nextIdx
                                    }
                                case .ended:
                                    if hoveredDetailIndex != nil {
                                        hoveredDetailIndex = nil
                                    }
                                }
                            }

                        if let hi = hoveredDetailIndex, hi >= 0 && hi < detailSeries.count,
                           let plotFrame = proxy.plotFrame {
                            let plotRect = geo[plotFrame]
                            let pt = detailSeries[hi]
                            let anchorX = proxy.position(forX: hi) ?? (plotRect.width / 2)
                            DSPlotFloatingTooltip(
                                plotRect: plotRect,
                                anchorX: anchorX,
                                chipWidth: DSChartTooltipChip.Style.compact.totalWidth,
                                chipHeight: DSChartTooltipChip.Style.compact.height
                            ) {
                                DSChartTooltipChip(
                                    title: pt.label,
                                    uploadText: Fmt.bytes(pt.wanUp),
                                    downloadText: Fmt.bytes(pt.wanDown),
                                    style: .compact
                                )
                            }
                        }
                    }
                }
            }
            .frame(height: 124)
        }
    }
}
