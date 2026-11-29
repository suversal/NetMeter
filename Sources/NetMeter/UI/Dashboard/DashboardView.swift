import AppKit
import SwiftUI

/// B1 主窗口导航与统一工具栏：左侧 .sidebar 毛玻璃分组导航 + 右侧 .windowBackground 统一工具栏与内容区
struct DashboardView: View {
    @ObservedObject var appState: AppState
    @Environment(\.colorScheme) private var colorScheme
    @FocusState private var isToolbarSearchFocused: Bool

    private var supportsTimeRangePicker: Bool {
        switch appState.selectedDashboardSection {
        case .apps, .destinations, .events, .report:
            return true
        case .overview, .connections, .history, .settings:
            return false
        }
    }

    private var supportsSearchField: Bool {
        switch appState.selectedDashboardSection {
        case .connections, .apps, .destinations, .events:
            return true
        case .overview, .history, .report, .settings:
            return false
        }
    }

    private func badgeCount(for section: DashboardSection) -> Int {
        switch section {
        case .overview: return 0
        case .connections: return appState.activeConnectionsCount
        case .apps: return appState.allTodayRealApps.count
        case .destinations: return appState.todayDestinationsCount
        case .events: return appState.todayEventsCount + (appState.ongoingEvent != nil ? 1 : 0)
        case .history, .report, .settings: return 0
        }
    }

    private var currentLocationFilterLabel: String {
        switch appState.locationFilter {
        case .ispCountedOnly:
            let ispLocs = appState.knownLocations.filter(\.includeInISP)
            if ispLocs.count == 1, let first = ispLocs.first {
                return "\(first.name) · 对账"
            }
            return "计入对账位置"
        case .allLocations:
            return "全部位置"
        case .single(let locId):
            return appState.knownLocations.first(where: { $0.locationId == locId })?.name ?? "指定位置"
        }
    }

    var body: some View {
        DSInstantTooltipHost(coordinateSpaceName: "dashboardTooltipSpace") {
            HStack(spacing: 0) {
                sidebarPane
                    .frame(width: 196)
                    .background(
                        DSVisualEffectView(
                            material: .sidebar,
                            blendingMode: .behindWindow
                        )
                        .ignoresSafeArea()
                    )

                Divider()

                VStack(spacing: 0) {
                    unifiedToolbar
                    Divider()

                    ZStack {
                        switch appState.selectedDashboardSection {
                        case .overview:
                            OverviewPageView(appState: appState)
                        case .connections:
                            ConnectionsPageView(appState: appState)
                        case .apps:
                            AppsPageView(appState: appState)
                        case .destinations:
                            DestinationsPageView(appState: appState)
                        case .events:
                            EventsPageView(appState: appState)
                        case .history:
                            HistoryPageView(appState: appState)
                        case .report:
                            ReportPageView(appState: appState)
                        case .settings:
                            SettingsPageView(appState: appState)
                        }
                    }
                    .id(appState.selectedDashboardSection)
                    .transition(.opacity)
                    .animation(.easeOut(duration: 0.2), value: appState.selectedDashboardSection)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(nsColor: .windowBackgroundColor).ignoresSafeArea())
            }
            .ignoresSafeArea(.container, edges: .top)
        }
        .onChange(of: appState.searchFocusTrigger) { _, _ in
            if !supportsSearchField {
                appState.selectedDashboardSection = .apps
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                isToolbarSearchFocused = true
            }
        }
        .sheet(isPresented: $appState.isCommandPalettePresented) {
            CommandPaletteView(appState: appState)
        }
    }

    // MARK: - B1 左侧分组侧边栏（克制品牌区 + 细分隔线实时速率 + 三组导航 + 计数徽标）

    private var sidebarPane: some View {
        VStack(alignment: .leading, spacing: 0) {
            // 为透明标题栏红黄绿窗口按钮预留顶部空间
            Spacer().frame(height: DS.Space.xl + DS.Space.xxs)

            // 品牌区（去掉大块底色，克制通透）
            VStack(alignment: .leading, spacing: DS.Space.sm) {
                HStack(spacing: DS.Space.xs) {
                    ZStack {
                        RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
                            .fill(
                                LinearGradient(
                                    colors: [DS.Colors.brandNavyTop, DS.Colors.brandNavyBottom],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                            .frame(width: 28, height: 28)
                        HStack(spacing: 1) {
                            Image(systemName: "arrow.up")
                                .font(.system(size: 9.5, weight: .bold))
                                .foregroundStyle(DS.Colors.upload)
                            Image(systemName: "arrow.down")
                                .font(.system(size: 9.5, weight: .bold))
                                .foregroundStyle(DS.Colors.download)
                        }
                    }
                    VStack(alignment: .leading, spacing: 1) {
                        Text("NetMeter 3.0")
                            .font(.system(size: 13.5, weight: .bold))
                            .foregroundStyle(.primary)
                        Text("家庭上行流量对账")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }

                Divider().opacity(0.65)

                // 克制的双行实时公网速率小组件（固定宽高槽位，杜绝数字变化引发重排）
                VStack(spacing: DS.Space.xxs) {
                    HStack {
                        HStack(spacing: 4) {
                            Circle().fill(DS.Colors.upload).frame(width: 5.5, height: 5.5)
                            Text("公网上传")
                                .font(DS.Typography.secondary)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 2)
                        Text(verbatim: Fmt.menuRate(appState.wanUpRate))
                            .font(.system(size: 11, weight: .semibold, design: .rounded))
                            .monospacedDigit()
                            .lineLimit(1)
                            .foregroundStyle(DS.Colors.upload)
                            .frame(width: 72, height: 15, alignment: .trailing)
                    }
                    .frame(height: 16)
                    HStack {
                        HStack(spacing: 4) {
                            Circle().fill(DS.Colors.download).frame(width: 5.5, height: 5.5)
                            Text("公网下载")
                                .font(DS.Typography.secondary)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 2)
                        Text(verbatim: Fmt.menuRate(appState.wanDownRate))
                            .font(.system(size: 11, weight: .semibold, design: .rounded))
                            .monospacedDigit()
                            .lineLimit(1)
                            .foregroundStyle(DS.Colors.download)
                            .frame(width: 72, height: 15, alignment: .trailing)
                    }
                    .frame(height: 16)
                }

                Divider().opacity(0.65)
            }
            .padding(.horizontal, DS.Space.md)
            .padding(.bottom, DS.Space.xs)

            // 三组侧边栏导航：监控 / 分析 / 其他
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: DS.Space.md) {
                    ForEach(SidebarGroup.allCases) { group in
                        VStack(alignment: .leading, spacing: DS.Space.xxs) {
                            Text(verbatim: group.rawValue)
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(.tertiary)
                                .padding(.horizontal, DS.Space.xs)
                                .padding(.bottom, 2)

                            ForEach(DashboardSection.allCases.filter { $0.group == group }) { section in
                                sidebarRow(section)
                            }
                        }
                    }
                }
                .padding(.horizontal, DS.Space.sm)
                .padding(.vertical, DS.Space.xxs)
            }

            Spacer(minLength: DS.Space.xs)

            Divider().opacity(0.65)

            // 底部当前位置与采集状态（预留恒定 14pt 图标位，避免切换空闲状态时文字位移）
            HStack(spacing: 6) {
                Circle()
                    .fill(appState.nettopAvailable ? DS.Colors.statusNormal : DS.Colors.statusNotice)
                    .frame(width: 6.5, height: 6.5)
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: appState.activeLocation?.name ?? appState.networkSummary.networkTitle)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.primary.opacity(0.85))
                        .lineLimit(1)
                    Text(verbatim: "\(appState.networkSummary.interfaceName) · \(appState.networkSummary.localIP)")
                        .font(DS.Typography.monoCaption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                Image(systemName: "moon.zzz.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(DS.Colors.statusNotice)
                    .frame(width: 14, height: 14)
                    .opacity(appState.isUserIdle ? 1 : 0)
                    .dsTooltip(appState.isUserIdle ? "当前处于无人值守状态" : "", id: "dash_idle_moon")
            }
            .padding(.horizontal, DS.Space.md)
            .frame(height: 46)
        }
    }

    private func sidebarRow(_ section: DashboardSection) -> some View {
        let isSelected = appState.selectedDashboardSection == section
        let count = badgeCount(for: section)
        let isOngoingEventBadge = (section == .events && appState.ongoingEvent != nil)

        return Button {
            withAnimation(.easeOut(duration: 0.2)) {
                appState.selectedDashboardSection = section
            }
        } label: {
            HStack(spacing: DS.Space.xs) {
                Image(systemName: section.icon)
                    .font(.system(size: 13, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(isSelected ? DS.Colors.download : Color.secondary)
                    .frame(width: 18)

                Text(verbatim: section.rawValue)
                    .font(.system(size: 13, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? Color.primary : Color.primary.opacity(0.84))
                    .lineLimit(1)

                Spacer(minLength: 4)

                if count > 0 {
                    Text(verbatim: count > 99 ? "99+" : "\(count)")
                        .font(.system(size: 10, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .lineLimit(1)
                        .foregroundStyle(
                            isOngoingEventBadge
                                ? DS.Colors.statusAnomaly
                                : (section == .events ? DS.Colors.upload : Color.secondary)
                        )
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .frame(minWidth: 22)
                        .background(
                            (isOngoingEventBadge
                                ? DS.Colors.statusAnomaly.opacity(0.16)
                                : (section == .events ? DS.Colors.upload.opacity(0.15) : Color.primary.opacity(0.07))),
                            in: Capsule()
                        )
                        .fixedSize()
                }
            }
            .padding(.horizontal, DS.Space.xs)
            .frame(height: 30)
            .background(
                RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
                    .fill(
                        isSelected
                            ? DS.Colors.download.opacity(colorScheme == .dark ? 0.20 : 0.13)
                            : Color.clear
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - B1 顶部统一工具栏（位置切换器 · 时间范围 · 搜索/⌘K · 生成报告）

    private var unifiedToolbar: some View {
        HStack(spacing: DS.Space.xs) {
            // 当前页面标题
            HStack(spacing: DS.Space.xs) {
                Image(systemName: appState.selectedDashboardSection.icon)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(DS.Colors.download)
                Text(verbatim: appState.selectedDashboardSection.rawValue)
                    .font(.system(size: 15, weight: .bold))
                    .lineLimit(1)
            }

            Spacer(minLength: DS.Space.xs)

            // 1. A7 网络位置切换器
            Menu {
                Button {
                    appState.locationFilter = .ispCountedOnly
                } label: {
                    if appState.locationFilter == .ispCountedOnly {
                        Label("计入对账位置（默认）", systemImage: "checkmark")
                    } else {
                        Text("计入对账位置（默认）")
                    }
                }

                Button {
                    appState.locationFilter = .allLocations
                } label: {
                    if appState.locationFilter == .allLocations {
                        Label("全部网络位置合计", systemImage: "checkmark")
                    } else {
                        Text("全部网络位置合计")
                    }
                }

                if !appState.knownLocations.isEmpty {
                    Divider()
                    ForEach(appState.knownLocations) { loc in
                        let suffix = loc.includeInISP ? "（计入对账）" : "（不计对账）"
                        Button {
                            appState.locationFilter = .single(loc.locationId)
                        } label: {
                            if appState.locationFilter == .single(loc.locationId) {
                                Label("\(loc.name)\(suffix)", systemImage: "checkmark")
                            } else {
                                Text(verbatim: "\(loc.name)\(suffix)")
                            }
                        }
                    }
                }

                Divider()
                Button("管理网络位置…") {
                    appState.selectedDashboardSection = .settings
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "location.fill")
                        .font(.system(size: 10.5))
                        .foregroundStyle(DS.Colors.download)
                    Text(verbatim: currentLocationFilterLabel)
                        .font(.system(size: 11.5, weight: .medium))
                        .lineLimit(1)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, DS.Space.xs)
                .padding(.vertical, 5)
                .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
                        .strokeBorder(DS.Colors.cardBorder(colorScheme), lineWidth: 1)
                )
            }
            .menuStyle(.borderlessButton)
            .fixedSize()

            // 2. 时间范围选择器（应用/去向/事件/报告联动，其他页面显示当前维度提示）
            if supportsTimeRangePicker {
                Menu {
                    ForEach(AppTimeRange.allCases) { r in
                        Button {
                            appState.sharedTimeRange = r
                        } label: {
                            if appState.sharedTimeRange == r {
                                Label(r.rawValue, systemImage: "checkmark")
                            } else {
                                Text(verbatim: r.rawValue)
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "calendar")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                        Text(verbatim: appState.sharedTimeRange.rawValue)
                            .font(.system(size: 11.5, weight: .medium))
                            .lineLimit(1)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, DS.Space.xs)
                    .padding(.vertical, 5)
                    .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
                            .strokeBorder(DS.Colors.cardBorder(colorScheme), lineWidth: 1)
                    )
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }

            // 3. 搜索框 + ⌘K 命令面板入口（固定总宽并预留清除按钮槽位，输入首字符时绝不挤压左侧选择器）
            HStack(spacing: 5) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)

                TextField(
                    supportsSearchField ? "过滤当前页 (⌘F)…" : "搜索应用或域名…",
                    text: $appState.sharedSearchText
                )
                .textFieldStyle(.plain)
                .font(.system(size: 11.5))
                .focused($isToolbarSearchFocused)
                .frame(width: 114)
                .onSubmit {
                    if !supportsSearchField && !appState.sharedSearchText.isEmpty {
                        appState.selectedDashboardSection = .apps
                    }
                }

                Button {
                    appState.sharedSearchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .frame(width: 12, height: 12)
                }
                .buttonStyle(.plain)
                .opacity(appState.sharedSearchText.isEmpty ? 0 : 1)
                .disabled(appState.sharedSearchText.isEmpty)

                Button {
                    appState.isCommandPalettePresented = true
                } label: {
                    Text("⌘K")
                        .font(.system(size: 10, weight: .semibold, design: .rounded))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                }
                .buttonStyle(.plain)
                .dsTooltip("打开快捷命令面板 (⌘K)", id: "dash_cmd_k", preferredEdge: .bottom)
            }
            .padding(.horizontal, DS.Space.xs)
            .frame(height: 26)
            .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
                    .strokeBorder(DS.Colors.cardBorder(colorScheme), lineWidth: 1)
            )

            // 4. 一键「生成报告」入口按钮
            Button {
                withAnimation(.easeOut(duration: 0.2)) {
                    appState.selectedDashboardSection = .report
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "doc.richtext")
                        .font(.system(size: 11, weight: .semibold))
                    Text("生成报告")
                        .font(.system(size: 11.5, weight: .semibold))
                        .lineLimit(1)
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(DS.Colors.downloadGradient, in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
            }
            .buttonStyle(.plain)
            .fixedSize()
        }
        .padding(.horizontal, DS.Space.md)
        .frame(height: 50)
        .background(
            GeometryReader { geo in
                Color(nsColor: .windowBackgroundColor)
                    .onAppear {
                        syncWindowWidth(toolbarWidth: geo.size.width)
                    }
                    .onChange(of: geo.size.width) { _, newToolbarWidth in
                        syncWindowWidth(toolbarWidth: newToolbarWidth)
                    }
            }
        )
    }

    private func syncWindowWidth(toolbarWidth: CGFloat) {
        let fullW = round(toolbarWidth + 196)
        guard fullW >= 600, abs(appState.dashboardWindowWidth - fullW) >= 1 else { return }
        DispatchQueue.main.async {
            if abs(appState.dashboardWindowWidth - fullW) >= 1 {
                appState.dashboardWindowWidth = fullW
            }
        }
    }
}
