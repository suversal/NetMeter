import AppKit
import SwiftUI

/// B1 主窗口导航与统一工具栏：左侧 .sidebar 毛玻璃分组导航 + 右侧 .windowBackground 统一工具栏与内容区
struct DashboardView: View {
    @ObservedObject var appState: AppState
    @Environment(\.colorScheme) private var colorScheme
    @FocusState private var isToolbarSearchFocused: Bool
    @Namespace private var sidebarSelectionNS
    @State private var isWindowFullScreen: Bool = false

    private var activeSearchBinding: Binding<String> {
        appState.selectedDashboardSection == .toolbox ? $appState.toolboxSearchText : $appState.sharedSearchText
    }

    private var supportsLocationFilter: Bool {
        switch appState.selectedDashboardSection {
        case .overview, .apps, .destinations, .events, .history, .report:
            return true
        case .connections, .aiGuard, .ipAudit, .networkControl, .toolbox, .settings:
            return false
        }
    }

    private var supportsTimeRangePicker: Bool {
        switch appState.selectedDashboardSection {
        case .apps, .destinations, .events, .report:
            return true
        case .overview, .connections, .history, .aiGuard, .ipAudit, .networkControl, .toolbox, .settings:
            return false
        }
    }

    private var supportsSearchField: Bool {
        switch appState.selectedDashboardSection {
        case .connections, .apps, .destinations, .events, .toolbox:
            return true
        case .overview, .history, .aiGuard, .ipAudit, .networkControl, .report, .settings:
            return false
        }
    }

    private func badgeCount(for section: DashboardSection) -> Int {
        switch section {
        case .overview, .connections: return 0
        case .apps: return appState.allTodayRealApps.count
        case .destinations: return appState.todayDestinationsCount
        case .events: return appState.effectiveTodayEventsCount
        case .aiGuard: return appState.aiGuard.badgeAlertCount
        case .networkControl: return appState.networkControl.deadProxyAlert != nil ? 1 : 0
        case .history, .ipAudit, .toolbox, .report, .settings: return 0
        }
    }

    private var currentLocationFilterLabel: String {
        let masked = appState.settings.maskPublicIPs
        switch appState.locationFilter {
        case .ispCountedOnly:
            let ispLocs = appState.visibleLocations.filter(\.includeInISP)
            if ispLocs.count == 1, let first = ispLocs.first {
                return first.exportDisplayName(masked: masked, canonical: true)
            }
            return "固定宽带"
        case .hotspotOnly:
            return "仅手机热点"
        case .allLocations:
            return "全部网络"
        case .single(let locId):
            return appState.knownLocations.first(where: { $0.locationId == locId })?.exportDisplayName(masked: masked, canonical: true) ?? "指定网络"
        }
    }

    var body: some View {
        DSInstantTooltipHost(coordinateSpaceName: "dashboardTooltipSpace") {
            HStack(spacing: 0) {
                sidebarPane
                    .frame(width: 196)
                    .background(
                        ZStack {
                            DSVisualEffectView(
                                material: .sidebar,
                                blendingMode: .behindWindow
                            )
                            if colorScheme == .dark {
                                Color(red: 0.08, green: 0.105, blue: 0.16, opacity: 0.34)
                                LiquidGlassAuroraBackdrop(intensity: 0.45)
                            }
                        }
                        .ignoresSafeArea()
                    )

                Rectangle()
                    .fill(colorScheme == .dark ? DS.Glass.Border.hairlineDivider : Color.primary.opacity(0.08))
                    .frame(width: 0.5)
                    .ignoresSafeArea()

                VStack(spacing: 0) {
                    unifiedToolbar
                    if colorScheme == .dark {
                        LiquidGlassHairlineDivider(horizontalInset: 0)
                    } else {
                        Divider()
                    }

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
                        case .aiGuard:
                            AIGuardPageView(appState: appState)
                        case .ipAudit:
                            IPAuditPageView(appState: appState)
                        case .networkControl:
                            NetworkControlPageView(appState: appState)
                        case .toolbox:
                            ToolboxPageView(appState: appState)
                        case .report:
                            ReportPageView(appState: appState)
                        case .settings:
                            SettingsPageView(appState: appState)
                        }
                    }
                    .id(appState.selectedDashboardSection)
                    .transition(.asymmetric(
                        insertion: .opacity.combined(with: .offset(y: 6)),
                        removal: .opacity
                    ))
                    .animation(DS.Motion.stageTransition, value: appState.selectedDashboardSection)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(
                    ZStack {
                        if colorScheme == .dark {
                            Color(red: 0.082, green: 0.102, blue: 0.150)
                            LiquidGlassAuroraBackdrop(intensity: 0.95)
                        } else {
                            Color(nsColor: .windowBackgroundColor)
                        }
                    }
                    .ignoresSafeArea()
                )
                .overlay(alignment: .bottom) {
                    if let toast = appState.dashboardToastMessage {
                        dashboardToastHUD(toast)
                            .padding(.bottom, 18)
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                            .allowsHitTesting(false)
                    }
                }
                .animation(DS.Motion.snappySpring, value: appState.dashboardToastMessage)
            }
            .ignoresSafeArea(.container, edges: isWindowFullScreen ? [] : .top)
        }
        .onAppear {
            if let win = NSApp.keyWindow ?? NSApp.mainWindow {
                isWindowFullScreen = win.styleMask.contains(.fullScreen)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEnterFullScreenNotification)) { _ in
            isWindowFullScreen = true
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didExitFullScreenNotification)) { _ in
            isWindowFullScreen = false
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
                .environment(\.dsPalette, appState.settings.accentPalette)
                .environment(\.dsBandwidthUnit, appState.settings.bandwidthUnit)
        }
        .environment(\.dsPalette, appState.settings.accentPalette)
        .environment(\.dsBandwidthUnit, appState.settings.bandwidthUnit)
    }

    // MARK: - B1 左侧分组侧边栏（克制品牌区 + 细分隔线实时速率 + 三组导航 + 计数徽标）

    private var sidebarPane: some View {
        VStack(alignment: .leading, spacing: 0) {
            // 顶栏红黄绿按钮区 + 品牌头部均支持拖拽移动与双击缩放窗口（原生全屏时自动收窄顶栏占位）
            VStack(alignment: .leading, spacing: 0) {
                Spacer().frame(height: isWindowFullScreen ? DS.Space.sm : (DS.Space.xl + DS.Space.xxs))

                HStack(spacing: 9) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                            .fill(
                                LinearGradient(
                                    colors: [DS.Colors.brandNavyTop, DS.Colors.brandNavyBottom],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                                    .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.8)
                            )
                            .shadow(color: Color.black.opacity(0.22), radius: 3, x: 0, y: 1.5)
                            .frame(width: 30, height: 30)
                        HStack(spacing: 1) {
                            Image(systemName: "arrow.up")
                                .font(.system(size: 9.5, weight: .bold))
                                .foregroundStyle(DS.Colors.upload)
                            Image(systemName: "arrow.down")
                                .font(.system(size: 9.5, weight: .bold))
                                .foregroundStyle(DS.Colors.download)
                        }
                    }
                    VStack(alignment: .leading, spacing: 1.5) {
                        HStack(spacing: 5) {
                            Text("NetMeter")
                                .font(.system(size: 13.5, weight: .bold, design: .rounded))
                                .foregroundStyle(.primary)
                            Text("3.5")
                                .font(.system(size: 9, weight: .semibold, design: .rounded))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 4.5)
                                .padding(.vertical, 0.5)
                                .background(DS.Colors.subtleFill(colorScheme), in: Capsule())
                        }
                        Text("流量监控与网络护航")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, DS.Space.sm)
                .padding(.bottom, DS.Space.sm)
                .allowsHitTesting(false)
            }
            .background(WindowTitlebarInteractionArea())

            // 内嵌微质感实时速率舱（独立订阅 LiveRateState，并与全局速率统计范围联动）
            SidebarLiveRatePod(live: appState.live, rateScope: appState.settings.rateScope)
                .padding(.horizontal, DS.Space.sm)
                .padding(.bottom, DS.Space.sm)

            // 四组侧边栏导航：监控 / 分析 / 管控 / 更多
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: DS.Space.xs) {
                    ForEach(SidebarGroup.allCases) { group in
                        VStack(alignment: .leading, spacing: 1.5) {
                            Text(verbatim: group.rawValue)
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(.tertiary)
                                .padding(.horizontal, DS.Space.xs)
                                .padding(.bottom, 1)

                            ForEach(DashboardSection.allCases.filter { $0.group == group }) { section in
                                sidebarRow(section)
                            }
                        }
                    }
                }
                .padding(.horizontal, DS.Space.sm)
                .padding(.vertical, 2)
            }

            Spacer(minLength: DS.Space.xs)

            Divider().opacity(0.65)

            // 底部当前位置与采集状态（预留恒定 14pt 图标位，避免切换空闲状态时文字位移）
            HStack(spacing: 6) {
                Circle()
                    .fill(appState.nettopAvailable ? DS.Colors.statusNormal : DS.Colors.statusNotice)
                    .frame(width: 6.5, height: 6.5)
                VStack(alignment: .leading, spacing: 1) {
                    let sidebarLocTitle: String = {
                        let masked = appState.settings.maskPublicIPs
                        if let act = appState.activeLocation, !act.isInternalGapBucket {
                            return act.exportDisplayName(masked: masked, canonical: true)
                        }
                        let raw = appState.networkSummary.networkTitle
                        if masked, appState.networkSummary.isWiFi {
                            return Fmt.maskSSID(raw, masked: true, preservePlaceholders: appState.networkSummary.ssid.isEmpty)
                        }
                        return Fmt.maskIP(raw, masked: masked)
                    }()
                    Text(verbatim: sidebarLocTitle)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.primary.opacity(0.85))
                        .lineLimit(1)
                    Text(verbatim: "\(appState.networkSummary.interfaceName) · \(Fmt.maskIP(appState.networkSummary.localIP, masked: appState.settings.maskPublicIPs))")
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

    @ViewBuilder
    private func sidebarRow(_ section: DashboardSection) -> some View {
        if section == .connections {
            SidebarLiveConnectionsRow(
                live: appState.live,
                isSelected: appState.selectedDashboardSection == .connections,
                selectionNamespace: sidebarSelectionNS
            ) {
                withAnimation(DS.Motion.stageTransition) {
                    appState.selectedDashboardSection = .connections
                }
            }
        } else {
            SidebarRowButton(
                section: section,
                isSelected: appState.selectedDashboardSection == section,
                count: badgeCount(for: section),
                isOngoingEventBadge: (section == .events && appState.ongoingEvent != nil)
                    || (section == .networkControl && appState.networkControl.deadProxyAlert != nil)
                    || (section == .aiGuard && appState.aiGuard.badgeAlertCount > 0),
                selectionNamespace: sidebarSelectionNS
            ) {
                withAnimation(DS.Motion.stageTransition) {
                    appState.selectedDashboardSection = section
                }
            }
        }
    }

    // MARK: - B1 顶部统一工具栏（位置切换器 · 时间范围 · 搜索/⌘K · 对账报告，全控件严格统一 28pt 高度）

    private var unifiedToolbar: some View {
        HStack(spacing: DS.Space.xs) {
            // 当前页面标题（最高压缩优先级，窄窗下绝不截断为「去…」，支持双击缩放窗口）
            HStack(spacing: 7) {
                Image(systemName: appState.selectedDashboardSection.icon)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(DS.Colors.download)
                Text(verbatim: appState.selectedDashboardSection.rawValue)
                    .font(.system(size: 15, weight: .bold))
                    .lineLimit(1)
            }
            .fixedSize(horizontal: true, vertical: false)
            .layoutPriority(2)
            .allowsHitTesting(false)

            WindowTitlebarInteractionArea()
                .frame(minWidth: DS.Space.xs, maxWidth: .infinity, maxHeight: .infinity)

            // 1. A7 网络环境切换器（自动隐藏内部补算桶并合并同名拆分网络）
            if supportsLocationFilter {
                let locItems: [DSAuroraMenuItem] = {
                    var list: [DSAuroraMenuItem] = [
                        DSAuroraMenuItem(id: "isp", title: "仅固定宽带（排除热点）", icon: "wifi", isSelected: appState.locationFilter == .ispCountedOnly) {
                            appState.locationFilter = .ispCountedOnly
                        },
                        DSAuroraMenuItem(id: "hotspot", title: "仅手机热点", icon: "personalhotspot", isSelected: appState.locationFilter == .hotspotOnly) {
                            appState.locationFilter = .hotspotOnly
                        },
                        DSAuroraMenuItem(id: "all", title: "全部网络合计", icon: "globe", isSelected: appState.locationFilter == .allLocations) {
                            appState.locationFilter = .allLocations
                        }
                    ]
                    for (idx, loc) in appState.visibleLocations.enumerated() {
                        let suffix = loc.includeInISP ? "（宽带）" : "（热点）"
                        let isSelectedSingle: Bool = {
                            if case .single(let selId) = appState.locationFilter {
                                let selCanonical = appState.knownLocations.first(where: { $0.locationId == selId })?.canonicalDisplayName
                                return selId == loc.locationId || selCanonical == loc.canonicalDisplayName
                            }
                            return false
                        }()
                        list.append(
                            DSAuroraMenuItem(
                                id: "loc_\(loc.locationId)",
                                title: "\(loc.exportDisplayName(masked: appState.settings.maskPublicIPs, canonical: true))\(suffix)",
                                icon: loc.includeInISP ? "network" : "iphone.radiowaves.left.and.right",
                                isSelected: isSelectedSingle,
                                isDividerBefore: idx == 0
                            ) {
                                appState.locationFilter = .single(loc.locationId)
                            }
                        )
                    }
                    list.append(
                        DSAuroraMenuItem(id: "manage_loc", title: "管理网络环境…", icon: "gearshape", isDividerBefore: true) {
                            withAnimation(DS.Motion.stageTransition) {
                                appState.selectedDashboardSection = .settings
                            }
                        }
                    )
                    return list
                }()

                DSAuroraDropdownMenu(items: locItems, width: 220, alignTrailing: true) { isOpen in
                    HStack(spacing: 4.5) {
                        Image(systemName: "location.fill")
                            .font(.system(size: 10.5))
                            .foregroundStyle(DS.Glass.Accent.blue)
                        Text(verbatim: currentLocationFilterLabel)
                            .font(.system(size: 11.5, weight: .medium))
                            .lineLimit(1)
                            .frame(maxWidth: 124, alignment: .leading)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .rotationEffect(.degrees(isOpen ? 180 : 0))
                    }
                    .padding(.horizontal, 9)
                    .frame(height: 28)
                    .background(
                        isOpen ? DS.Glass.Accent.blue.opacity(0.18) : DS.Colors.subtleFill(colorScheme),
                        in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
                            .strokeBorder(isOpen ? DS.Glass.Accent.blue.opacity(0.45) : DS.Colors.cardBorder(colorScheme), lineWidth: 0.8)
                    )
                }
                .fixedSize(horizontal: true, vertical: false)
            }

            // 2. 时间范围选择器（应用/去向/事件/报告联动）
            if supportsTimeRangePicker {
                let rangeItems: [DSAuroraMenuItem] = AppTimeRange.allCases.map { r in
                    DSAuroraMenuItem(id: r.rawValue, title: r.rawValue, icon: "calendar", isSelected: appState.sharedTimeRange == r) {
                        appState.sharedTimeRange = r
                    }
                }
                DSAuroraDropdownMenu(items: rangeItems, width: 156, alignTrailing: true) { isOpen in
                    HStack(spacing: 4.5) {
                        Image(systemName: "calendar")
                            .font(.system(size: 11))
                            .foregroundStyle(isOpen ? DS.Glass.Accent.blue : .secondary)
                        Text(verbatim: appState.sharedTimeRange.rawValue)
                            .font(.system(size: 11.5, weight: .medium))
                            .lineLimit(1)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .rotationEffect(.degrees(isOpen ? 180 : 0))
                    }
                    .padding(.horizontal, 9)
                    .frame(height: 28)
                    .background(
                        isOpen ? DS.Glass.Accent.blue.opacity(0.18) : DS.Colors.subtleFill(colorScheme),
                        in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
                            .strokeBorder(isOpen ? DS.Glass.Accent.blue.opacity(0.45) : DS.Colors.cardBorder(colorScheme), lineWidth: 0.8)
                    )
                }
                .fixedSize(horizontal: true, vertical: false)
            }

            // 3. 搜索框（仅支持筛选页面显示输入框，工具箱使用独立筛选状态避免污染其他页）+ ⌘K 快捷面板入口
            if supportsSearchField {
                let searchPrompt = appState.selectedDashboardSection == .toolbox ? "筛选工具箱结果…" : "筛选当前列表…"
                HStack(spacing: 5) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)

                    TextField(searchPrompt, text: activeSearchBinding)
                        .textFieldStyle(.plain)
                        .font(.system(size: 11.5))
                        .focused($isToolbarSearchFocused)
                        .frame(minWidth: 88, idealWidth: 122, maxWidth: 156)
                        .onExitCommand {
                            if !activeSearchBinding.wrappedValue.isEmpty {
                                activeSearchBinding.wrappedValue = ""
                            }
                            isToolbarSearchFocused = false
                        }

                    if !activeSearchBinding.wrappedValue.isEmpty {
                        Button {
                            activeSearchBinding.wrappedValue = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .frame(width: 13, height: 13)
                        }
                        .buttonStyle(.plain)
                        .dsPointingHand()
                        .fixedSize()
                        .accessibilityLabel("清除筛选关键词")
                    }

                    Button {
                        appState.isCommandPalettePresented = true
                    } label: {
                        Text("⌘K")
                            .font(.system(size: 10, weight: .semibold, design: .rounded))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1.5)
                            .background(Color.primary.opacity(0.075), in: RoundedRectangle(cornerRadius: 4.5, style: .continuous))
                            .fixedSize()
                    }
                    .buttonStyle(.plain)
                    .dsPointingHand()
                    .fixedSize()
                    .dsTooltip("快捷跳转与动作面板 (⌘K)", id: "dash_cmd_k", preferredEdge: .bottom)
                }
                .padding(.horizontal, 8.5)
                .frame(height: 28)
                .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
                        .strokeBorder(
                            isToolbarSearchFocused ? DS.Colors.download.opacity(0.55) : DS.Colors.cardBorder(colorScheme),
                            lineWidth: 0.8
                        )
                )
            } else {
                Button {
                    appState.isCommandPalettePresented = true
                } label: {
                    HStack(spacing: 5.5) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                        Text("快捷搜索与指令")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Text("⌘K")
                            .font(.system(size: 10, weight: .semibold, design: .rounded))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1.5)
                            .background(Color.primary.opacity(0.075), in: RoundedRectangle(cornerRadius: 4.5, style: .continuous))
                            .fixedSize()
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
                .fixedSize(horizontal: true, vertical: false)
                .dsTooltip("打开全局搜索与快捷命令面板 (⌘K)", id: "dash_cmd_k_btn", preferredEdge: .bottom)
            }

            // 4. 克制精致的「流量报告」入口（已在报告页时自动降噪收起高亮）
            if appState.selectedDashboardSection != .report {
                Button {
                    appState.selectedDashboardSection = .report
                } label: {
                    HStack(spacing: 4.5) {
                        Image(systemName: "doc.text.magnifyingglass")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(DS.Colors.download)
                        Text("流量报告")
                            .font(.system(size: 11.5, weight: .semibold))
                            .lineLimit(1)
                            .foregroundStyle(.primary)
                    }
                    .padding(.horizontal, 10)
                    .frame(height: 28)
                    .background(
                        RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
                            .fill(DS.Colors.download.opacity(colorScheme == .dark ? 0.16 : 0.11))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
                            .strokeBorder(DS.Colors.download.opacity(0.32), lineWidth: 0.8)
                    )
                }
                .buttonStyle(.plain)
                .dsPointingHand()
                .fixedSize(horizontal: true, vertical: false)
            }
        }
        .padding(.horizontal, DS.Space.md)
        .frame(height: 50)
        .background(
            ZStack {
                GeometryReader { geo in
                    (colorScheme == .dark
                        ? Color(red: 0.090, green: 0.115, blue: 0.175, opacity: 0.42)
                        : Color(nsColor: .windowBackgroundColor))
                        .onAppear {
                            syncWindowWidth(toolbarWidth: geo.size.width)
                        }
                        .onChange(of: geo.size.width) { _, newToolbarWidth in
                            syncWindowWidth(toolbarWidth: newToolbarWidth)
                        }
                }
                WindowTitlebarInteractionArea()
            }
        )
    }

    private func dashboardToastHUD(_ message: String) -> some View {
        let isWarn = message.contains("失败") || message.contains("无法") || message.contains("错误")
        return HStack(spacing: 6.5) {
            Image(systemName: isWarn ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(isWarn ? DS.Colors.statusAnomaly : DS.Colors.statusNormal)
            Text(verbatim: message)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7.5)
        .background(
            ZStack {
                Capsule()
                    .fill(colorScheme == .dark ? Color(red: 0.08, green: 0.10, blue: 0.17, opacity: 0.92) : DS.Colors.cardHoverSurface(colorScheme))
                if colorScheme == .dark {
                    LiquidGlassAuroraBackdrop(intensity: 0.65)
                        .clipShape(Capsule())
                }
            }
        )
        .overlay(
            Capsule()
                .strokeBorder(
                    colorScheme == .dark
                        ? AnyShapeStyle(DS.Glass.Border.windowTopLitGradient(highContrast: false))
                        : AnyShapeStyle(DS.Colors.cardBorderGradient(colorScheme, hovered: true)),
                    lineWidth: 0.75
                )
        )
        .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.38 : 0.12), radius: 12, x: 0, y: 4)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(message)
    }

    private func syncWindowWidth(toolbarWidth: CGFloat) {
        let fullW = round(toolbarWidth + 196)
        guard fullW >= 600 else { return }
        let bucketW: CGFloat = fullW < 1080 ? 1020 : (fullW < 1100 ? 1090 : 1180)
        guard appState.dashboardWindowWidth != bucketW else { return }
        DispatchQueue.main.async {
            if appState.dashboardWindowWidth != bucketW {
                appState.dashboardWindowWidth = bucketW
            }
        }
    }
}

private struct SidebarLiveRatePod: View {
    @ObservedObject var live: LiveRateState
    let rateScope: RateScopeMode
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let upRate = rateScope == .wanOnly ? live.wanUpRate : live.totalUpRate
        let downRate = rateScope == .wanOnly ? live.wanDownRate : live.totalDownRate
        let upLabel = rateScope == .wanOnly ? "公网上传" : "总上传"
        let downLabel = rateScope == .wanOnly ? "公网下载" : "总下载"

        VStack(spacing: 5) {
            HStack {
                HStack(spacing: 5) {
                    Circle().fill(DS.Colors.upload).frame(width: 5.5, height: 5.5)
                    Text(verbatim: upLabel)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 2)
                DSTableRateText(bytesPerSec: upRate, color: DS.Colors.upload, fontSize: 11.5, mutedWhenZero: false)
                    .frame(width: 76, height: 15, alignment: .trailing)
            }
            .frame(height: 16)

            Divider().opacity(0.35)

            HStack {
                HStack(spacing: 5) {
                    Circle().fill(DS.Colors.download).frame(width: 5.5, height: 5.5)
                    Text(verbatim: downLabel)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 2)
                DSTableRateText(bytesPerSec: downRate, color: DS.Colors.download, fontSize: 11.5, mutedWhenZero: false)
                    .frame(width: 76, height: 15, alignment: .trailing)
            }
            .frame(height: 16)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: DS.Glass.Radius.md, style: .continuous)
                .fill(colorScheme == .dark ? Color(red: 0.06, green: 0.08, blue: 0.14, opacity: 0.45) : DS.Colors.subtleFill(colorScheme))
        )
        .overlay(
            RoundedRectangle(cornerRadius: DS.Glass.Radius.md, style: .continuous)
                .strokeBorder(
                    colorScheme == .dark
                        ? AnyShapeStyle(LinearGradient(colors: [Color.white.opacity(0.14), Color.white.opacity(0.05)], startPoint: .top, endPoint: .bottom))
                        : AnyShapeStyle(DS.Colors.cardBorder(colorScheme)),
                    lineWidth: 0.65
                )
        )
    }
}

private struct SidebarLiveConnectionsRow: View {
    @ObservedObject var live: LiveRateState
    let isSelected: Bool
    let selectionNamespace: Namespace.ID
    let action: () -> Void

    var body: some View {
        SidebarRowButton(
            section: .connections,
            isSelected: isSelected,
            count: live.activeConnectionsCount,
            isOngoingEventBadge: false,
            selectionNamespace: selectionNamespace,
            action: action
        )
    }
}

private struct SidebarRowButton: View {
    let section: DashboardSection
    let isSelected: Bool
    let count: Int
    let isOngoingEventBadge: Bool
    let selectionNamespace: Namespace.ID
    let action: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: DS.Space.xs) {
                Image(systemName: section.icon)
                    .font(.system(size: 13, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(isSelected ? DS.Colors.download : (isHovered ? Color.primary.opacity(0.85) : Color.secondary))
                    .frame(width: 18)

                Text(verbatim: section.rawValue)
                    .font(.system(size: 13, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? Color.primary : Color.primary.opacity(isHovered ? 0.96 : 0.84))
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
                                : (section == .events ? DS.Colors.upload.opacity(0.15) : Color.primary.opacity(0.065))),
                            in: Capsule()
                        )
                        .fixedSize()
                }
            }
            .padding(.horizontal, DS.Space.xs)
            .frame(height: 27)
            .background {
                if isSelected {
                    RoundedRectangle(cornerRadius: DS.Glass.Radius.sm, style: .continuous)
                        .fill(DS.Glass.Accent.blue.opacity(colorScheme == .dark ? 0.22 : 0.12))
                        .overlay(
                            RoundedRectangle(cornerRadius: DS.Glass.Radius.sm, style: .continuous)
                                .strokeBorder(
                                    colorScheme == .dark
                                        ? AnyShapeStyle(LinearGradient(colors: [DS.Glass.Accent.blue.opacity(0.45), DS.Glass.Accent.blue.opacity(0.16)], startPoint: .top, endPoint: .bottom))
                                        : AnyShapeStyle(DS.Colors.download.opacity(0.20)),
                                    lineWidth: 0.75
                                )
                        )
                        .matchedGeometryEffect(id: "sidebarActiveRowPill", in: selectionNamespace)
                } else if isHovered {
                    RoundedRectangle(cornerRadius: DS.Glass.Radius.sm, style: .continuous)
                        .fill(colorScheme == .dark ? Color.white.opacity(0.06) : DS.Colors.subtleFill(colorScheme))
                }
            }
            .animation(DS.Motion.shouldReduceMotion ? nil : .spring(response: 0.20, dampingFraction: 0.86), value: isSelected)
            .animation(DS.Motion.hoverMicro, value: isHovered)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .dsPointingHand()
        .onHover { hovering in
            if isHovered != hovering {
                isHovered = hovering
            }
        }
        .accessibilityLabel(count > 0 ? "\(section.rawValue)，\(count) 项" : section.rawValue)
    }
}

/// 顶部透明标题栏与统一工具栏空白区的原生窗口交互层：支持单指拖拽移动窗口 + 双击按系统设置缩放（最大化/还原）窗口
struct WindowTitlebarInteractionArea: NSViewRepresentable {
    @MainActor private static var lastDoubleClickZoomTime: TimeInterval = 0

    @MainActor
    static func performSystemDoubleClickAction(in targetWindow: NSWindow? = nil) {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastDoubleClickZoomTime > 0.30 else { return }
        lastDoubleClickZoomTime = now

        guard let win = targetWindow ?? NSApp.keyWindow ?? NSApp.mainWindow else { return }
        let action = UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") ?? "Maximize"
        if action == "Minimize" {
            win.performMiniaturize(nil)
        } else if action != "None" {
            win.zoom(nil)
        }
    }

    func makeNSView(context: Context) -> NSView {
        TitlebarHitNSView()
    }

    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class TitlebarHitNSView: NSView {
        override var mouseDownCanMoveWindow: Bool { true }

        override func mouseDown(with event: NSEvent) {
            if event.clickCount == 2 {
                let win = self.window
                Task { @MainActor in
                    WindowTitlebarInteractionArea.performSystemDoubleClickAction(in: win)
                }
                return
            }
            self.window?.performDrag(with: event)
        }
    }
}
