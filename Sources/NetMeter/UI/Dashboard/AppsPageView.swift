import AppKit
import Charts
import SwiftUI

/// B4 应用流量明细页：统一 44pt 行高、主行 24pt 图标、子行缩进 24pt + 18pt 图标、分类标签、空闲时上传、迷你趋势、可收起 .inspector 与 A10 快捷操作
struct AppsPageView: View {
    @ObservedObject var appState: AppState
    @Environment(\.colorScheme) private var colorScheme

    @State private var selectedCategoryFilter: AppCategory? = nil
    @State private var customStart: Date = Calendar.current.date(byAdding: .day, value: -6, to: Date()) ?? Date()
    @State private var customEnd: Date = Date()

    @State private var allRows: [AppUsageRow]
    @State private var proxyAttrRows: [ProxyAttributionRow] = []
    @State private var expandedProxyProcesses: Set<String> = ["verge-mihomo", "mihomo", "clash", "clash-meta", "sing-box", "xray", "v2ray"]
    @State private var selectedRowID: AppUsageRow.ID? = nil
    @State private var showInspector: Bool
    @State private var showTerminateConfirm: Bool = false
    @State private var actionFeedbackMessage: String? = nil

    @State private var sortOrder: [KeyPathComparator<AppUsageRow>] = [
        .init(\.wanUp, order: .reverse)
    ]
    @State private var detailSeries: [(label: String, wanUp: UInt64, wanDown: UInt64, lanUp: UInt64)]
    @State private var hoveredDetailIndex: Int?

    init(
        appState: AppState,
        initialRows: [AppUsageRow] = [],
        initialDetailSeries: [(label: String, wanUp: UInt64, wanDown: UInt64, lanUp: UInt64)] = [],
        initialHoveredDetailIndex: Int? = nil
    ) {
        self.appState = appState
        _showInspector = State(initialValue: appState.dashboardWindowWidth >= 1100 || initialHoveredDetailIndex != nil)
        _allRows = State(initialValue: initialRows)
        _detailSeries = State(initialValue: initialDetailSeries)
        _hoveredDetailIndex = State(initialValue: initialHoveredDetailIndex)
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
            let s = min(customStart, customEnd)
            let e = max(customStart, customEnd)
            let sameDay = cal.isDate(s, inSameDayAs: e)
            return (TimeBucket.startOfDay(s), TimeBucket.endOfDay(e), sameDay)
        }
    }

    private func proxyChildren(for proxyProc: String, parentRow: AppUsageRow) -> [AppUsageRow] {
        let items = proxyAttrRows.filter { $0.proxyProcess == proxyProc && ($0.estWanUp > 0 || $0.estWanDown > 0) }
        guard !items.isEmpty else { return [] }

        var children: [AppUsageRow] = items.map { attr in
            let cat = AppCategoryCatalog.classify(
                process: attr.appProcess,
                displayName: attr.displayName,
                bundleId: attr.bundleId,
                overrides: appState.settings.appCategoryOverrides
            )
            return AppUsageRow(
                process: attr.appProcess,
                displayName: attr.displayName,
                bundleId: attr.bundleId,
                path: attr.path,
                category: cat,
                wanUp: attr.estWanUp,
                wanDown: attr.estWanDown,
                lanUp: 0,
                lanDown: 0,
                idleWanUp: attr.estIdleWanUp,
                trendSparkline: [],
                isProxiedEstimate: true,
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

    private var topLevelSortedRows: [AppUsageRow] {
        let q = appState.sharedSearchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var list = allRows

        if let cat = selectedCategoryFilter {
            list = list.filter { row in
                if row.category == cat { return true }
                if ProxyDetector.isProxyCore(row.process) {
                    return proxyChildren(for: row.process, parentRow: row).contains { $0.category == cat }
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
        return list.sorted(using: sortOrder)
    }

    private var displayedRows: [AppUsageRow] {
        var result: [AppUsageRow] = []
        for row in topLevelSortedRows {
            result.append(row)
            if ProxyDetector.isProxyCore(row.process), expandedProxyProcesses.contains(row.process) {
                var kids = proxyChildren(for: row.process, parentRow: row)
                if let cat = selectedCategoryFilter, row.category != cat {
                    kids = kids.filter { $0.category == cat }
                }
                result.append(contentsOf: kids)
            }
        }
        return result
    }

    private var selectedRow: AppUsageRow? {
        guard let id = selectedRowID else { return topLevelSortedRows.first }
        if let hit = displayedRows.first(where: { $0.id == id }) {
            return hit
        }
        return topLevelSortedRows.first
    }

    var body: some View {
        VStack(spacing: 0) {
            categoryFilterBar
            Divider()

            if displayedRows.isEmpty {
                DSEmptyStateView(
                    symbol: "square.stack.3d.up",
                    title: "所选条件下暂无应用流量记录",
                    message: "可切换全部分类或调整右上角时间范围与位置过滤器查看更多历史应用记录。",
                    actionTitle: (selectedCategoryFilter != nil || !appState.sharedSearchText.isEmpty) ? "重置筛选" : nil,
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
        .inspector(isPresented: $showInspector) {
            inspectorPane
                .foregroundStyle(DS.Colors.primaryText(colorScheme))
                .background(DS.Colors.inspectorSurface(colorScheme))
                .environment(\.colorScheme, colorScheme)
                .inspectorColumnWidth(min: 224, ideal: 242, max: 285)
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
            Text("将通过 macOS 标准 NSRunningApplication.terminate 请求该应用正常保存并退出。")
        }
        .onAppear {
            showInspector = appState.dashboardWindowWidth >= 1100
            reloadAppRows(flushFirst: false)
            appState.collector.flushPendingAsync {
                reloadAppRows(flushFirst: false)
            }
            if let focus = appState.focusedAppProcess {
                focusTargetProcess(focus)
                appState.focusedAppProcess = nil
            }
        }
        .onChange(of: appState.dashboardWindowWidth) { _, newW in
            showInspector = newW >= 1100
        }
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
        .onChange(of: customStart) { _, _ in if appState.sharedTimeRange == .custom { reloadAppRows(flushFirst: false) } }
        .onChange(of: customEnd) { _, _ in if appState.sharedTimeRange == .custom { reloadAppRows(flushFirst: false) } }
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
        if let hit = allRows.first(where: { $0.process == proc || $0.memberProcesses.contains(proc) || $0.displayName == proc }) {
            selectedRowID = hit.id
        } else if let attr = proxyAttrRows.first(where: { $0.appProcess == proc || $0.displayName == proc }) {
            expandedProxyProcesses.insert(attr.proxyProcess)
            selectedRowID = "proxy_child::\(attr.proxyProcess)::\(attr.mergeKey)"
        }
        if !showInspector { showInspector = true }
    }

    // MARK: - A5 顶部分类筛选胶囊栏

    private var categoryFilterBar: some View {
        HStack(spacing: DS.Space.xs) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 3) {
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
            }

            if appState.sharedTimeRange == .custom {
                DatePicker("从", selection: $customStart, displayedComponents: .date)
                    .datePickerStyle(.compact)
                    .font(DS.Typography.secondary)
                DatePicker("至", selection: $customEnd, displayedComponents: .date)
                    .datePickerStyle(.compact)
                    .font(DS.Typography.secondary)
            }

            Text(verbatim: "\(topLevelSortedRows.count) 项")
                .font(DS.Typography.secondary)
                .monospacedDigit()
                .lineLimit(1)
                .foregroundStyle(.secondary)
                .frame(minWidth: 38, alignment: .trailing)

            Button {
                showInspector.toggle()
            } label: {
                Image(systemName: "sidebar.trailing")
                    .font(.system(size: 12, weight: .medium))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .dsTooltip(showInspector ? "收起右侧应用详情栏" : "展开右侧应用详情栏", id: "apps_inspector_toggle", preferredEdge: .bottom)
        }
        .padding(.horizontal, DS.Space.md)
        .frame(height: 38)
    }

    private func categoryPill(title: String, symbol: String, tint: Color, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 3) {
                Image(systemName: symbol)
                    .font(.system(size: 9, weight: .semibold))
                Text(verbatim: title)
                    .font(.system(size: 10.5, weight: isSelected ? .semibold : .regular))
                    .fixedSize()
            }
            .foregroundStyle(isSelected ? tint : Color.primary.opacity(0.78))
            .padding(.horizontal, 5.5)
            .padding(.vertical, 4)
            .background(
                isSelected ? tint.opacity(0.16) : DS.Colors.subtleFill(colorScheme),
                in: Capsule()
            )
            .overlay(
                Capsule().strokeBorder(isSelected ? tint.opacity(0.45) : Color.clear, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }

    // MARK: - B4 标准 7 列表格（行高 44，主行图标 24，子行缩进 24 + 图标 18，数值列右对齐等宽）

    private var tablePane: some View {
        Table(displayedRows, selection: $selectedRowID, sortOrder: $sortOrder) {
            TableColumn("应用", value: \.displayName) { row in
                appNameCell(row)
                    .frame(height: 38)
            }
            .width(min: 148, ideal: 192, max: 320)

            TableColumn("分类标签") { row in
                DSCategoryBadge(category: row.category)
                    .frame(height: 38, alignment: .leading)
            }
            .width(min: 82, ideal: 88, max: 112)

            TableColumn("公网 ↑", value: \.wanUp) { row in
                Text(verbatim: (row.isProxyBreakdownChild ? "≈" : "") + Fmt.bytes(row.wanUp))
                    .font(.system(size: 11.5, weight: (!row.isProxyBreakdownChild && row.wanUp > 0) ? .semibold : .regular, design: .monospaced))
                    .monospacedDigit()
                    .minimumScaleFactor(0.82)
                    .foregroundStyle(row.wanUp > 0 ? (row.isProxyBreakdownChild ? DS.Colors.upload.opacity(0.84) : DS.Colors.upload) : .secondary)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, minHeight: 38, alignment: .trailing)
            }
            .width(min: 62, ideal: 72, max: 108)

            TableColumn("公网 ↓", value: \.wanDown) { row in
                Text(verbatim: (row.isProxyBreakdownChild ? "≈" : "") + Fmt.bytes(row.wanDown))
                    .font(DS.Typography.monoSmall)
                    .monospacedDigit()
                    .minimumScaleFactor(0.82)
                    .foregroundStyle(row.wanDown > 0 ? (row.isProxyBreakdownChild ? DS.Colors.download.opacity(0.84) : DS.Colors.download) : .secondary)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, minHeight: 38, alignment: .trailing)
            }
            .width(min: 62, ideal: 72, max: 108)

            TableColumn("空闲时 ↑", value: \.idleWanUp) { row in
                Text(verbatim: row.idleWanUp > 0 ? ((row.isProxyBreakdownChild ? "≈" : "") + Fmt.bytes(row.idleWanUp)) : "0 B")
                    .font(DS.Typography.monoSmall)
                    .monospacedDigit()
                    .minimumScaleFactor(0.82)
                    .foregroundStyle(row.idleWanUp > 0 ? DS.Colors.statusNotice : Color.secondary.opacity(0.6))
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, minHeight: 38, alignment: .trailing)
            }
            .width(min: 62, ideal: 72, max: 105)

            TableColumn("局域网 ↑↓", value: \.lanTotal) { row in
                Text(verbatim: row.isProxyBreakdownChild ? "—" : Fmt.bytes(row.lanTotal))
                    .font(DS.Typography.monoSmall)
                    .monospacedDigit()
                    .minimumScaleFactor(0.82)
                    .foregroundStyle(row.lanTotal > 0 ? DS.Colors.lan : .secondary)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, minHeight: 38, alignment: .trailing)
            }
            .width(min: 66, ideal: 76, max: 115)

            TableColumn("迷你趋势") { row in
                rowSparklineCell(row)
                    .frame(height: 38)
            }
            .width(min: 44, ideal: 50, max: 82)
        }
    }

    @ViewBuilder
    private func appNameCell(_ row: AppUsageRow) -> some View {
        if row.isProxyBreakdownChild {
            HStack(spacing: 6) {
                Spacer().frame(width: 24)
                Image(nsImage: AppResolver.shared.icon(rawName: row.process, bundleId: row.bundleId, path: row.path))
                    .resizable()
                    .frame(width: 18, height: 18)
                Text(verbatim: row.displayName)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if row.isProxiedEstimate && !row.isUnattributedHistory {
                    Text("经代理")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(DS.Colors.download)
                        .padding(.horizontal, 4.5)
                        .padding(.vertical, 1)
                        .background(DS.Colors.download.opacity(0.14), in: Capsule())
                        .fixedSize()
                }
            }
        } else {
            let isProxy = ProxyDetector.isProxyCore(row.process)
            let hasKids = isProxy && !proxyChildren(for: row.process, parentRow: row).isEmpty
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
                }

                Image(nsImage: AppResolver.shared.icon(rawName: row.process, bundleId: row.bundleId, path: row.path))
                    .resizable()
                    .frame(width: 24, height: 24)

                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: row.displayName)
                        .font(DS.Typography.bodyMedium)
                        .lineLimit(1)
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

    @ViewBuilder
    private func rowSparklineCell(_ row: AppUsageRow) -> some View {
        let vals = row.trendSparkline
        if row.isProxyBreakdownChild || vals.isEmpty || vals.allSatisfy({ $0 == 0 }) {
            Capsule()
                .fill(Color.primary.opacity(0.06))
                .frame(height: 2)
                .frame(height: 20)
                .allowsHitTesting(false)
        } else {
            Chart {
                ForEach(Array(vals.enumerated()), id: \.offset) { idx, v in
                    AreaMark(x: .value("i", idx), y: .value("v", max(0, v)))
                        .interpolationMethod(.monotone)
                        .foregroundStyle(DS.Colors.uploadAreaGradient)
                    LineMark(x: .value("i", idx), y: .value("v", max(0, v)))
                        .interpolationMethod(.monotone)
                        .lineStyle(StrokeStyle(lineWidth: 1.4))
                        .foregroundStyle(DS.Colors.upload)
                }
            }
            .chartXAxis(.hidden)
            .chartYAxis(.hidden)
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

                    if !app.isProxyBreakdownChild {
                        Divider()

                        VStack(alignment: .leading, spacing: DS.Space.xs) {
                            Text(activeRangeTimestamps.isHourly ? "分时流量趋势（按小时）" : "分日流量趋势（按天）")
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
                                        y: .value("字节", Double(item.wanUp))
                                    )
                                    .foregroundStyle(DS.Colors.uploadGradient)
                                    .position(by: .value("类目", "公网↑"))
                                    .cornerRadius(2)

                                    BarMark(
                                        x: .value("序号", idx),
                                        y: .value("字节", Double(item.wanDown))
                                    )
                                    .foregroundStyle(DS.Colors.downloadGradient)
                                    .position(by: .value("类目", "公网↓"))
                                    .cornerRadius(2)
                                }

                                if let hi = hoveredDetailIndex, hi >= 0 && hi < detailSeries.count {
                                    RuleMark(x: .value("悬停", hi))
                                        .foregroundStyle(Color.secondary.opacity(0.4))
                                        .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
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
                                                switch phase {
                                                case .active(let loc):
                                                    if let plotFrame = proxy.plotFrame, !detailSeries.isEmpty {
                                                        let plotRect = geo[plotFrame]
                                                        let x = loc.x - plotRect.origin.x
                                                        if x >= -2 && x <= plotRect.width + 2,
                                                           let rawIdx: Double = proxy.value(atX: min(max(0, x), plotRect.width)) {
                                                            hoveredDetailIndex = min(detailSeries.count - 1, max(0, Int(round(rawIdx))))
                                                        } else {
                                                            hoveredDetailIndex = nil
                                                        }
                                                    }
                                                case .ended:
                                                    hoveredDetailIndex = nil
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

                        Divider()

                        let memberSet = Set(app.memberProcesses)
                        let liveConns = appState.activeConnections.filter { memberSet.contains($0.process) }
                        VStack(alignment: .leading, spacing: 6) {
                            Text(verbatim: "当前活跃连接 (\(liveConns.count))")
                                .font(.system(size: 12, weight: .semibold))

                            if liveConns.isEmpty {
                                Text("当前无活跃套接字连接")
                                    .font(DS.Typography.secondary)
                                    .foregroundStyle(.tertiary)
                                    .padding(.vertical, 4)
                            } else {
                                ForEach(liveConns.prefix(12)) { conn in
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
                                                .foregroundStyle(DS.Colors.upload)
                                        }
                                        HStack(spacing: 4) {
                                            Text(verbatim: conn.remoteAddress == "*" ? "*:* (监听/组播)" : "\(conn.remoteAddress):\(conn.remotePort)")
                                                .font(DS.Typography.monoCaption)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                                .truncationMode(.middle)
                                            Spacer(minLength: 2)
                                            Text(verbatim: "↓\(Fmt.menuRate(conn.downRate))")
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
        guard let app = selectedRow, !app.isProxyBreakdownChild else {
            detailSeries = []
            return
        }
        let procs = app.memberProcesses
        let range = activeRangeTimestamps
        let loc = appState.locationFilter
        appState.db.querySingleAppHourlyAsync(
            processes: procs,
            from: range.start,
            to: range.end,
            locationFilter: loc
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
