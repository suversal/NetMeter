import AppKit
import Combine
import Foundation
import SwiftUI

/// 高频实时速率与瞬时会话独立可观察状态（单次采样合并为 1 次 objectWillChange，彻底隔离主窗口表格/图表免受每 1~2 秒全局广播重排）
@MainActor
final class LiveRateState: ObservableObject {
    var totalUpRate: Double = 0
    var totalDownRate: Double = 0
    var wanUpRate: Double = 0
    var wanDownRate: Double = 0
    var lanUpRate: Double = 0
    var lanDownRate: Double = 0
    var rateHistory: [RatePoint] = []
    var liveTopProcesses: [LiveProcessRateItem] = []
    var sessionUpBytes: UInt64 = 0
    var sessionDownBytes: UInt64 = 0
    var activeConnectionsCount: Int = 0

    func applyTick(
        totalUp: Double,
        totalDown: Double,
        wanUp: Double,
        wanDown: Double,
        lanUp: Double,
        lanDown: Double,
        history: [RatePoint],
        topProcesses: [LiveProcessRateItem]?,
        sessionUp: UInt64,
        sessionDown: UInt64,
        connectionsCount: Int = 0
    ) {
        objectWillChange.send()
        totalUpRate = totalUp
        totalDownRate = totalDown
        wanUpRate = wanUp
        wanDownRate = wanDown
        lanUpRate = lanUp
        lanDownRate = lanDown
        rateHistory = history
        if let topProcesses {
            liveTopProcesses = topProcesses
        }
        sessionUpBytes = sessionUp
        sessionDownBytes = sessionDown
        activeConnectionsCount = connectionsCount
    }

    func notifyManualMutation() {
        objectWillChange.send()
    }
}

/// UI 响应式状态中心（v3：统一管理网络位置过滤、A1 今日洞察、A2 事件徽标、A3 空闲状态、A4 去向徽标、A5 分类统计与 A10 快捷命令面板）
@MainActor
final class AppState: ObservableObject {
    let db: Database
    let collector: TrafficCollector
    let live = LiveRateState()
    let diagnostics = NetworkDiagnosticsService()
    let speedTest = SpeedTestService()
    let networkControl = NetworkControlService()
    let toolbox = NetworkToolboxService()
    let ipAudit = IPPrivacyAuditService()
    let vpsBenchmark = VPSBenchmarkService()
    let aiGuard = AIGuardService()
    let networkDoctor = NetworkDoctorService()
    @Published var requestedToolboxTab: ToolboxPageView.ToolKind? = nil
    @Published var requestedDestinationsGroup: DestinationsPageView.GroupDimension? = nil
    @Published var requestedIPAuditFilter: IPAuditPageView.AuditSectionFilter? = nil
    @Published var requestedNetworkControlTab: NetworkControlPageView.ControlTab? = nil
    @Published var requestedScrollToBufferbloat: Bool = false
    @Published var dashboardToastMessage: String? = nil
    private var dashboardToastTask: Task<Void, Never>? = nil
    private var geoBadgesCancellable: AnyCancellable? = nil
    private var deadProxyCancellable: AnyCancellable? = nil
    private var aiGuardBadgeCancellable: AnyCancellable? = nil

    @Published var settings: AppSettingsData {
        didSet {
            guard settings != oldValue else { return }
            let paletteChanged = settings.accentPalette != oldValue.accentPalette
            let unitChanged = settings.bandwidthUnit != oldValue.bandwidthUnit
            if paletteChanged {
                DS.activePalette = settings.accentPalette
            }
            if unitChanged {
                Fmt.activeBandwidthUnit = settings.bandwidthUnit
            }
            if settings.pingPreset != oldValue.pingPreset || settings.customPingHost != oldValue.customPingHost {
                diagnostics.configure(preset: settings.pingPreset, customHost: settings.customPingHost)
            }
            db.saveSettings(settings)

            let collectorChanged = settings.interfaceSampleSeconds != oldValue.interfaceSampleSeconds
                || settings.flowRefreshMode != oldValue.flowRefreshMode
                || settings.reverseDNSEnabled != oldValue.reverseDNSEnabled
                || settings.eventThresholdMbps != oldValue.eventThresholdMbps
                || settings.eventMinDurationSeconds != oldValue.eventMinDurationSeconds
                || settings.idleThresholdSeconds != oldValue.idleThresholdSeconds
                || settings.customLANCIDRs != oldValue.customLANCIDRs
                || settings.menuBarMode != oldValue.menuBarMode
                || settings.alertsEnabled != oldValue.alertsEnabled
                || settings.alertIdleSummaryEnabled != oldValue.alertIdleSummaryEnabled
                || settings.alertNewProcessHeavyTrafficEnabled != oldValue.alertNewProcessHeavyTrafficEnabled
                || settings.hotspotGuardEnabled != oldValue.hotspotGuardEnabled
            if collectorChanged {
                collector.updateSettings(settings)
            }

            let statsAggregationChanged = settings.billingStartDay != oldValue.billingStartDay
                || settings.selectedLocationFilterKey != oldValue.selectedLocationFilterKey
                || settings.appCategoryOverrides != oldValue.appCategoryOverrides
            if statsAggregationChanged {
                refreshAggregatedStatsAsync()
            }

            if settings.menuBarMode != oldValue.menuBarMode { menuRateHistory = [] }
            let menuBarChanged = settings.menuBarMode != oldValue.menuBarMode
                || settings.rateScope != oldValue.rateScope
                || paletteChanged
                || unitChanged
            if menuBarChanged {
                onMenuBarNeedsRefresh?()
            }

            let hotKeyChanged = settings.globalHotKeyEnabled != oldValue.globalHotKeyEnabled
                || settings.globalHotKeyCode != oldValue.globalHotKeyCode
                || settings.globalHotKeyModifiers != oldValue.globalHotKeyModifiers
            if hotKeyChanged {
                onHotKeySettingsChanged?()
            }

            if settings.showInDock != oldValue.showInDock {
                NSApp.setActivationPolicy(settings.showInDock ? .regular : .accessory)
                if settings.showInDock {
                    NSApp.activate(ignoringOtherApps: true)
                }
            }
            if settings.popoverTopCount != oldValue.popoverTopCount {
                onPopoverSizeNeedsRefresh?()
            }
        }
    }

    var locationFilter: LocationFilterSelection {
        get { LocationFilterSelection.fromStorageKey(settings.selectedLocationFilterKey) }
        set { settings.selectedLocationFilterKey = newValue.storageKey }
    }

    var menuUpRate: Double = 0
    var menuDownRate: Double = 0
    var menuWanUpRate: Double = 0
    var menuRateHistory: [RatePoint] = []
    @Published var isUploadAlertActive: Bool = false

    var isPopoverVisible: Bool = false {
        didSet {
            diagnostics.setPopoverVisible(isPopoverVisible)
            collector.setUIVisible(isPopoverVisible || isDashboardVisible)
            if isPopoverVisible && !oldValue {
                applyLatestSnapshotToPublishedUI(forceDerivedRefresh: true)
                diagnostics.notifyLocalIPMaybeChanged(networkSummary.localIP)
                networkControl.refreshAllAsync(preferredBSD: networkSummary.interfaceName)
            }
        }
    }

    var isDashboardVisible: Bool = false {
        didSet {
            collector.setUIVisible(isPopoverVisible || isDashboardVisible)
            if isDashboardVisible && !oldValue {
                applyLatestSnapshotToPublishedUI(forceDerivedRefresh: true)
                if selectedDashboardSection == .ipAudit {
                    diagnostics.notifyLocalIPMaybeChanged(networkSummary.localIP)
                } else {
                    diagnostics.refreshHardwareStatusAsync()
                }
                networkControl.refreshAllAsync(preferredBSD: networkSummary.interfaceName)
                collector.flushPendingAsync()
            }
        }
    }

    /// 供侧边栏徽标与今日洞察共用的去重后突发事件计数（消除已落盘 ongoingEvent 被 +1 二次累加）
    var effectiveTodayEventsCount: Int {
        guard let ongoing = ongoingEvent else { return todayEventsCount }
        if ongoing.id > 0 && dbSnapshotCapturedOngoingId == ongoing.id {
            return max(1, todayEventsCount)
        }
        return todayEventsCount + 1
    }

    // 实时速率透传访问器（底层存储于独立 LiveRateState，修改时不触发 AppState 全局重绘）
    var totalUpRate: Double {
        get { live.totalUpRate }
        set { guard live.totalUpRate != newValue else { return }; live.notifyManualMutation(); live.totalUpRate = newValue }
    }
    var totalDownRate: Double {
        get { live.totalDownRate }
        set { guard live.totalDownRate != newValue else { return }; live.notifyManualMutation(); live.totalDownRate = newValue }
    }
    var wanUpRate: Double {
        get { live.wanUpRate }
        set { guard live.wanUpRate != newValue else { return }; live.notifyManualMutation(); live.wanUpRate = newValue }
    }
    var wanDownRate: Double {
        get { live.wanDownRate }
        set { guard live.wanDownRate != newValue else { return }; live.notifyManualMutation(); live.wanDownRate = newValue }
    }
    var lanUpRate: Double {
        get { live.lanUpRate }
        set { guard live.lanUpRate != newValue else { return }; live.notifyManualMutation(); live.lanUpRate = newValue }
    }
    var lanDownRate: Double {
        get { live.lanDownRate }
        set { guard live.lanDownRate != newValue else { return }; live.notifyManualMutation(); live.lanDownRate = newValue }
    }
    var rateHistory: [RatePoint] {
        get { live.rateHistory }
        set { live.notifyManualMutation(); live.rateHistory = newValue }
    }
    var liveTopProcesses: [LiveProcessRateItem] {
        get { live.liveTopProcesses }
        set { live.notifyManualMutation(); live.liveTopProcesses = newValue }
    }
    @Published var isUserIdle: Bool = false

    @Published var networkSummary: NetworkSummary = .placeholder
    @Published var activeLocation: NetworkLocationRecord? = nil
    @Published var knownLocations: [NetworkLocationRecord] = []

    /// 过滤内部停机续算桶并按规范化名称合并历史同名拆分记录，使下拉菜单与设置页干净清爽且不丢失任何历史统计
    var visibleLocations: [NetworkLocationRecord] {
        let activeCanonical = activeLocation?.canonicalDisplayName
        let sorted = knownLocations
            .filter { !$0.isInternalGapBucket }
            .sorted { a, b in
                let aActive = (a.canonicalDisplayName == activeCanonical)
                let bActive = (b.canonicalDisplayName == activeCanonical)
                if aActive != bActive { return aActive }
                return a.lastSeenTs > b.lastSeenTs
            }
        var seen = Set<String>()
        var result: [NetworkLocationRecord] = []
        for loc in sorted {
            let key = loc.canonicalDisplayName
            guard !key.isEmpty, seen.insert(key).inserted else { continue }
            result.append(loc)
        }
        return result
    }
    @Published var nettopAvailable: Bool = true
    var lastConnectionSampleAt: Date? { latestSnapshot?.lastConnectionSampleAt }
    @Published var cumulative64: [String: IfStat] = [:]
    @Published var bootTime: Int = Counters.bootTime()
    @Published var sinceDate: Date = Date()

    // 统计与洞察（受顶部位置切换器过滤）
    @Published var todayBucket: TrafficBucket = TrafficBucket()
    @Published var yesterdaySamePeriodBucket: TrafficBucket = TrafficBucket()
    @Published var currentMonthBucket: TrafficBucket = TrafficBucket()
    @Published var billingCycleBucket: TrafficBucket = TrafficBucket()
    @Published var last7DaysBucket: TrafficBucket = TrafficBucket()
    @Published var last30DaysBucket: TrafficBucket = TrafficBucket()
    @Published var topWanUploadApps: [AppUsageRow] = []
    @Published var topWanDownloadApps: [AppUsageRow] = []
    @Published var allTodayRealApps: [AppUsageRow] = []
    @Published var todayCategoryBreakdown: [(category: AppCategory, wanUp: UInt64)] = []
    @Published var todayCategoryDownBreakdown: [(category: AppCategory, wanDown: UInt64)] = []
    @Published var todayProxyAttributions: [ProxyAttributionRow] = []
    @Published var todayHourlyPoints: [HourlyTrafficPoint] = []
    @Published var monthDailyPoints: [PeriodTrafficRow] = []
    @Published var dailyInsight: DailyInsightSummary = DailyInsightSummary()
    @Published var ongoingEvent: UploadEventRecord? = nil

    // 侧边栏徽标计数与数据库落盘递增通知（修复 V8：避免子页面每 2 秒随实时数据包重查 SQLite）
    @Published var todayEventsCount: Int = 0
    @Published var todayDestinationsCount: Int = 0
    var activeConnectionsCount: Int {
        get { live.activeConnectionsCount }
        set {
            guard live.activeConnectionsCount != newValue else { return }
            live.notifyManualMutation()
            live.activeConnectionsCount = newValue
        }
    }
    @Published var activeConnections: [ActiveConnection] = []
    @Published var rdnsVersionTick: Int = 0
    @Published var dbFlushGeneration: Int = 0
    @Published var geoBadgesVersionTick: Int = 0

    // 全局统一导航、工具栏与命令面板状态（B1 & A10）
    @Published var selectedDashboardSection: DashboardSection = .overview {
        didSet {
            guard selectedDashboardSection != oldValue else { return }
            if selectedDashboardSection == .overview {
                recomputeLiveDerivedPublishedState(updateLiveTopProcesses: false)
            } else if (selectedDashboardSection == .connections || selectedDashboardSection == .apps),
                      let snap = latestSnapshot {
                activeConnections = Array(snap.activeConnections.prefix(250))
            }
        }
    }
    @Published var sharedTimeRange: AppTimeRange = .today
    @Published var sharedCustomStart: Date = Calendar.autoupdatingCurrent.date(byAdding: .day, value: -6, to: Date()) ?? Date()
    @Published var sharedCustomEnd: Date = Date()
    @Published var sharedSearchText: String = ""
    @Published var toolboxSearchText: String = ""
    @Published var searchFocusTrigger: Int = 0
    @Published var isCommandPalettePresented: Bool = false
    @Published var focusedAppProcess: String? = nil
    @Published var dashboardWindowWidth: CGFloat = 1180
    @Published var connectionsViewMode: ConnectionsViewMode = .activeSockets

    func showDashboardToast(_ message: String) {
        dashboardToastMessage = message
        dashboardToastTask?.cancel()
        dashboardToastTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            guard !Task.isCancelled, let self, self.dashboardToastMessage == message else { return }
            self.dashboardToastMessage = nil
        }
    }

    // 手机热点防偷跑看门狗、单次连接会话记账与新外联标记
    @Published var isHotspotActive: Bool = false
    @Published var sessionStartedAt: Date = Date()
    // 两次会话可在同一秒开始，提醒去重键应跟随会话切换和手动清零。
    private(set) var sessionID: UInt64 = 0
    var sessionUpBytes: UInt64 {
        get { live.sessionUpBytes }
        set { guard live.sessionUpBytes != newValue else { return }; live.notifyManualMutation(); live.sessionUpBytes = newValue }
    }
    var sessionDownBytes: UInt64 {
        get { live.sessionDownBytes }
        set { guard live.sessionDownBytes != newValue else { return }; live.notifyManualMutation(); live.sessionDownBytes = newValue }
    }
    @Published var hotspotHogCandidate: LiveProcessRateItem? = nil
    @Published var firstSeenUploadAppNames: Set<String> = []

    private var sessionLocationId: String = ""
    private var lastConnectedAutoRuleLocationId: String = ""
    private var sessionBaselineUp: UInt64? = nil
    private var sessionBaselineDown: UInt64? = nil

    var onMenuBarNeedsRefresh: (() -> Void)?
    var onPopoverSizeNeedsRefresh: (() -> Void)?
    var onOpenDashboardRequested: ((DashboardSection, String?) -> Void)?
    var onAlertCheckRequested: ((Double, TrafficBucket?, TrafficBucket?) -> Void)?
    var onSmartAlertCheckRequested: ((CollectorLiveSnapshot, UInt64, UInt64) -> Void)?
    var onHotKeySettingsChanged: (() -> Void)?

    private var dbTodayBase = TrafficBucket()
    private var dbMonthBase = TrafficBucket()
    private var dbCycleBase = TrafficBucket()
    private var dbLast7DaysBase = TrafficBucket()
    private var dbLast30DaysBase = TrafficBucket()
    private var dbTodayProcsBase: [AppUsageRow] = []
    private var dbTodayProxyAttrBase: [ProxyAttributionRow] = []
    private var dbPrior7DaysAvgWanUp: UInt64 = 0
    private var dbPrior7DaysAvgWanDown: UInt64 = 0
    private var dbPrior7DaysActive: Int = 0
    private var dbPrior7DaysUploadNames: Set<String> = []
    private(set) var prior7DaysTrafficApps: TrafficAppHistory?
    private var latestSnapshot: CollectorLiveSnapshot?
    private var lastDBRefreshDayKey: String = ""
    private var cachedDayStartTs: Int = -1
    private var cachedDayEndTs: Int = -1
    private var cachedDayKeyString: String = ""
    private var aggQueryGeneration: UInt64 = 0
    private var awaitingCommittedTotals = false
    private var dbSnapshotCapturedOngoingId: Int64? = nil
    private var lastDerivedPendingToday = TrafficBucket()
    private var lastDerivedOngoingEvent: UploadEventRecord? = nil
    private var lastDerivedRefreshTimestamp: TimeInterval = 0
    private var pendingSessionUpBytes: UInt64 = 0
    private var pendingSessionDownBytes: UInt64 = 0
    private var sessionCarryUpBytes: UInt64 = 0
    private var sessionCarryDownBytes: UInt64 = 0
    private var sessionLastRawUp: UInt64 = 0
    private var sessionLastRawDown: UInt64 = 0
    private var hasDeferredScrollSnapshot: Bool = false
    private var hasDeferredGeoTick: Bool = false
    private var hasDeferredRDNSTick: Bool = false
    private var rdnsDebouncePending: Bool = false
    private var scrollEndObserverToken: UUID? = nil

    init(db: Database) {
        var loadedSettings = db.loadSettings()
        if db.getMeta("migrated_120hz_sample_1s") == nil {
            loadedSettings.interfaceSampleSeconds = 1
            db.setMeta("migrated_120hz_sample_1s", "1")
            db.saveSettings(loadedSettings)
        }
        let initialBaseline = db.loadBaseline()
        DS.activePalette = loadedSettings.accentPalette
        Fmt.activeBandwidthUnit = loadedSettings.bandwidthUnit
        self.db = db
        self.settings = loadedSettings
        self.sinceDate = initialBaseline.since
        self.collector = TrafficCollector(db: db, initialSettings: loadedSettings)
        self.diagnostics.configure(preset: loadedSettings.pingPreset, customHost: loadedSettings.customPingHost)
        self.geoBadgesCancellable = self.diagnostics.$remoteGeoBadges
            .dropFirst()
            .debounce(for: .milliseconds(250), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, self.isDashboardVisible,
                      (self.selectedDashboardSection == .destinations || self.selectedDashboardSection == .connections) else { return }
                if DSScrollActivityMonitor.shared.isLiveScrolling {
                    self.hasDeferredGeoTick = true
                } else {
                    self.geoBadgesVersionTick &+= 1
                }
            }
        self.deadProxyCancellable = self.networkControl.$deadProxyAlert
            .removeDuplicates()
            .sink { [weak self] _ in
                guard let self, self.isDashboardVisible else { return }
                self.objectWillChange.send()
            }
        self.aiGuardBadgeCancellable = self.aiGuard.$badgeAlertCount
            .removeDuplicates()
            .sink { [weak self] _ in
                guard let self, self.isDashboardVisible else { return }
                self.objectWillChange.send()
            }

        #if !NETMETER_TESTS
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let info = NetworkInfoReader.current()
            DispatchQueue.main.async { [weak self] in
                if self?.networkSummary == .placeholder {
                    self?.networkSummary = info
                }
            }
        }
        #endif

        ReverseDNSResolver.shared.onResolved = { [weak self] in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isDashboardVisible,
                      (self.selectedDashboardSection == .connections || self.selectedDashboardSection == .destinations) else { return }
                guard !self.rdnsDebouncePending else { return }
                self.rdnsDebouncePending = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) { [weak self] in
                    guard let self else { return }
                    self.rdnsDebouncePending = false
                    guard self.isDashboardVisible else { return }
                    if DSScrollActivityMonitor.shared.isLiveScrolling {
                        self.hasDeferredRDNSTick = true
                    } else {
                        self.rdnsVersionTick &+= 1
                    }
                }
            }
        }

        self.collector.onSnapshot = { [weak self] snap, didFlush in
            DispatchQueue.main.async { [weak self] in
                self?.handleSnapshot(snap, didFlush: didFlush)
            }
        }

        self.scrollEndObserverToken = DSScrollActivityMonitor.shared.addScrollEndHandler { [weak self] in
            guard let self else { return }
            if self.hasDeferredGeoTick {
                self.hasDeferredGeoTick = false
                if self.isDashboardVisible {
                    self.geoBadgesVersionTick &+= 1
                }
            }
            if self.hasDeferredRDNSTick {
                self.hasDeferredRDNSTick = false
                if self.isDashboardVisible {
                    self.rdnsVersionTick &+= 1
                }
            }
            if self.hasDeferredScrollSnapshot {
                self.hasDeferredScrollSnapshot = false
                if self.isPopoverVisible || self.isDashboardVisible {
                    self.applyLatestSnapshotToPublishedUI(forceDerivedRefresh: false)
                }
            }
        }

        refreshAggregatedStatsAsync()
    }

    func start() {
        collector.start()
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 900_000_000)
            guard let self else { return }
            // 冷启动默认仅刷新本机网卡与系统代理配置，不主动向外网发送公网 IP 探针，严守本地优先与热点零偷跑原则
            self.diagnostics.refreshHardwareStatusAsync()
            self.networkControl.refreshAllAsync()
            if self.isPopoverVisible {
                self.diagnostics.refreshNetworkAndIPs(force: false)
            }
        }
    }

    func inspectTargetInIPAudit(_ target: String) {
        let cleaned = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, cleaned != "*" else { return }
        selectedDashboardSection = .ipAudit
        ipAudit.queryCustomTargetIP(cleaned)
    }

    func setCategoryOverride(for app: AppUsageRow, category: AppCategory?) {
        let key = !app.bundleId.isEmpty ? app.bundleId : app.displayName
        if let category {
            settings.appCategoryOverrides[key] = category
        } else {
            settings.appCategoryOverrides.removeValue(forKey: key)
        }
    }

    func onAIGuardPageVisibilityChanged(_ visible: Bool) {
        let conns = latestSnapshot?.activeConnections ?? activeConnections
        let ports = latestSnapshot?.discoveredProxyPorts ?? []
        aiGuard.setPageVisible(
            visible,
            connections: conns,
            discoveredProxyPorts: ports,
            diagnostics: diagnostics,
            ipAudit: ipAudit
        )
    }

    func runAIGuardExitCheckNow() {
        let ports = latestSnapshot?.discoveredProxyPorts ?? []
        aiGuard.runExitAndBypassCheck(
            discoveredProxyPorts: ports,
            diagnostics: diagnostics,
            ipAudit: ipAudit,
            triggerNote: "手动检查出口"
        )
    }

    func runFullAIGuardCheckupNow() {
        let conns = latestSnapshot?.activeConnections ?? activeConnections
        let ports = latestSnapshot?.discoveredProxyPorts ?? []
        aiGuard.runFullCheckup(
            connections: conns,
            discoveredProxyPorts: ports,
            diagnostics: diagnostics,
            ipAudit: ipAudit
        )
    }

    func runAIGuardDiagnosisNow(preset: AIDiagnosisPreset? = nil) {
        let locId = activeLocation?.locationId ?? "default"
        let locName = activeLocation?.canonicalDisplayName ?? activeLocation?.name ?? "当前网络"
        aiGuard.runOneClickDiagnosis(
            preset: preset,
            locationId: locId,
            locationName: locName,
            diagnostics: diagnostics
        )
    }

    func refreshAIGuardNow(forceProcessRefresh: Bool = false) {
        let conns = latestSnapshot?.activeConnections ?? activeConnections
        let ports = latestSnapshot?.discoveredProxyPorts ?? []
        if forceProcessRefresh {
            aiGuard.refreshPassiveLocalAuditAsync(diagnostics: diagnostics, ipAudit: ipAudit)
        }
        aiGuard.evaluateSnapshot(
            connections: conns,
            discoveredProxyPorts: ports,
            diagnostics: diagnostics,
            ipAudit: ipAudit,
            forceProcessRefresh: forceProcessRefresh,
            isPageVisible: isDashboardVisible && selectedDashboardSection == .aiGuard
        )
    }

    func isLocationIncluded(_ locId: String, activeOverride: NetworkLocationRecord? = nil) -> Bool {
        switch locationFilter {
        case .allLocations:
            return true
        case .single(let target):
            if locId == target { return true }
            let targetCanonical = knownLocations.first(where: { $0.locationId == target })?.canonicalDisplayName
            guard let targetCanonical, !targetCanonical.isEmpty else { return false }
            if let hit = knownLocations.first(where: { $0.locationId == locId }) {
                return hit.canonicalDisplayName == targetCanonical
            }
            if let act = activeOverride ?? activeLocation ?? latestSnapshot?.activeLocation, act.locationId == locId {
                return act.canonicalDisplayName == targetCanonical
            }
            return false
        case .ispCountedOnly:
            if locId == "loc_unattributed_gap" || locId == "loc_offline" { return false }
            if let hit = knownLocations.first(where: { $0.locationId == locId }) {
                return hit.includeInISP
            }
            if let act = activeOverride ?? activeLocation ?? latestSnapshot?.activeLocation, act.locationId == locId {
                return act.includeInISP
            }
            return false
        case .hotspotOnly:
            if locId == "loc_unattributed_gap" || locId == "loc_offline" { return false }
            if let hit = knownLocations.first(where: { $0.locationId == locId }) {
                return !hit.includeInISP
            }
            if let act = activeOverride ?? activeLocation ?? latestSnapshot?.activeLocation, act.locationId == locId {
                return !act.includeInISP
            }
            return false
        }
    }

    private func filteredPendingBucket(from snap: CollectorLiveSnapshot?) -> TrafficBucket {
        guard let snap else { return TrafficBucket() }
        var sum = TrafficBucket()
        for (locId, b) in snap.pendingTodayByLoc where isLocationIncluded(locId) {
            sum.add(b)
        }
        return sum
    }

    private func filteredPendingProcs(from snap: CollectorLiveSnapshot?) -> [String: Database.ProcessDeltaRecord] {
        guard let snap else { return [:] }
        var out: [String: Database.ProcessDeltaRecord] = [:]
        for (locId, pMap) in snap.pendingTodayProcsByLoc where isLocationIncluded(locId) {
            for (proc, rec) in pMap {
                var cur = out[proc] ?? Database.ProcessDeltaRecord(process: proc, bundleId: rec.bundleId, path: rec.path)
                if cur.bundleId.isEmpty && !rec.bundleId.isEmpty { cur.bundleId = rec.bundleId }
                if cur.path.isEmpty && !rec.path.isEmpty { cur.path = rec.path }
                cur.wanUp &+= rec.wanUp
                cur.wanDown &+= rec.wanDown
                cur.lanUp &+= rec.lanUp
                cur.lanDown &+= rec.lanDown
                cur.idleWanUp &+= rec.idleWanUp
                out[proc] = cur
            }
        }
        return out
    }

    private func filteredPendingProxyAttrs(from snap: CollectorLiveSnapshot?) -> [String: Database.ProxyAttributionRecord] {
        guard let snap else { return [:] }
        var out: [String: Database.ProxyAttributionRecord] = [:]
        for (locId, aMap) in snap.pendingTodayProxyAttrsByLoc where isLocationIncluded(locId) {
            for (key, rec) in aMap {
                var cur = out[key] ?? Database.ProxyAttributionRecord(proxyProcess: rec.proxyProcess, appProcess: rec.appProcess, bundleId: rec.bundleId, path: rec.path)
                if cur.bundleId.isEmpty && !rec.bundleId.isEmpty { cur.bundleId = rec.bundleId }
                if cur.path.isEmpty && !rec.path.isEmpty { cur.path = rec.path }
                cur.estWanUp &+= rec.estWanUp
                cur.estWanDown &+= rec.estWanDown
                cur.estIdleWanUp &+= rec.estIdleWanUp
                out[key] = cur
            }
        }
        return out
    }

    var latestRateHistoryFallback: [RatePoint] {
        latestSnapshot?.rateHistory ?? []
    }

    private func handleSnapshot(_ snap: CollectorLiveSnapshot, didFlush: Bool) {
        latestSnapshot = snap
        diagnostics.updateDiscoveredProxyPorts(snap.discoveredProxyPorts)
        if isPopoverVisible || (isDashboardVisible && selectedDashboardSection == .ipAudit) {
            diagnostics.notifyLocalIPMaybeChanged(snap.networkSummary.localIP)
        }

        menuWanUpRate = snap.wanUpRate
        if settings.menuBarMode == .graphAndDualLine {
            menuRateHistory = snap.rateHistory
        }
        switch settings.rateScope {
        case .totalInterface:
            menuUpRate = snap.totalUpRate
            menuDownRate = snap.totalDownRate
        case .wanOnly:
            menuUpRate = snap.wanUpRate
            menuDownRate = snap.wanDownRate
        }
        onMenuBarNeedsRefresh?()

        let tsSec = Int(snap.timestamp.timeIntervalSince1970)
        if tsSec < cachedDayStartTs || tsSec >= cachedDayEndTs {
            cachedDayStartTs = TimeBucket.startOfDay(snap.timestamp)
            cachedDayEndTs = TimeBucket.endOfDay(snap.timestamp)
            cachedDayKeyString = Fmt.dayKeyFormatter.string(from: snap.timestamp)
        }
        let curDayKey = cachedDayKeyString
        let isDayRollover = !lastDBRefreshDayKey.isEmpty && curDayKey != lastDBRefreshDayKey
        if isDayRollover {
            prior7DaysTrafficApps = nil
            // 午夜跨日瞬间立即清零内存旧日基线，并在新日 DB 快照就绪前暂缓配额比对，杜绝 00:00:01 拿昨日/上周期流量误报超限
            dbTodayBase = TrafficBucket()
            dbTodayProcsBase = []
            dbTodayProxyAttrBase = []
        }
        if didFlush { awaitingCommittedTotals = true }
        if didFlush || curDayKey != lastDBRefreshDayKey {
            refreshAggregatedStatsAsync(now: snap.timestamp)
        }

        // 先更新会话与热点累计字节，再触发告警检查（确保隐藏窗口时热点看门狗也能读到真实会话流量，修复 #7）
        let precomputedTopProcs: [LiveProcessRateItem]? = isPopoverVisible ? buildLiveTopProcesses(from: snap) : nil
        updateSessionAndHotspotState(from: snap, precomputedTopProcs: precomputedTopProcs)

        // 数据库换日只影响配额，热点、摘要与高上传状态清理必须每帧独立评估。
        let quotaReady = settings.alertsEnabled && settings.quotaAlertEnabled
            && !isDayRollover && !lastDBRefreshDayKey.isEmpty && !awaitingCommittedTotals
        let needToday = quotaReady || settings.alertIdleSummaryEnabled
        let pending = needToday ? filteredPendingBucket(from: snap) : TrafficBucket()
        let liveToday = needToday ? mergedBucket(base: dbTodayBase, pending: pending) : dbTodayBase
        onAlertCheckRequested?(
            snap.wanUpRate,
            quotaReady ? liveToday : nil,
            quotaReady ? mergedBucket(base: dbCycleBase, pending: pending) : nil
        )

        if let smartHandler = onSmartAlertCheckRequested {
            smartHandler(snap, liveToday.idleWanUp, liveToday.idleWanDown)
        }

        let aiPageVisible = isDashboardVisible && selectedDashboardSection == .aiGuard && !DSScrollActivityMonitor.shared.isLiveScrolling
        if aiPageVisible {
            aiGuard.evaluateSnapshot(
                connections: snap.activeConnections,
                discoveredProxyPorts: snap.discoveredProxyPorts,
                diagnostics: diagnostics,
                ipAudit: ipAudit,
                forceProcessRefresh: false,
                isPageVisible: true
            )
        } else {
            aiGuard.checkProxyNodeSwitchIfNeeded(
                discoveredProxyPorts: snap.discoveredProxyPorts,
                diagnostics: diagnostics,
                ipAudit: ipAudit
            )
        }

        if isPopoverVisible || isDashboardVisible {
            if DSScrollActivityMonitor.shared.isLiveScrolling && !isPopoverVisible && !didFlush {
                hasDeferredScrollSnapshot = true
            } else {
                hasDeferredScrollSnapshot = false
                applySnapshotToPublishedProperties(snap, forceDerivedRefresh: didFlush, precomputedTopProcs: precomputedTopProcs)
            }
        }
    }

    func applyLatestSnapshotToPublishedUI(forceDerivedRefresh: Bool = false) {
        if let snap = latestSnapshot {
            applySnapshotToPublishedProperties(snap, forceDerivedRefresh: forceDerivedRefresh)
        }
    }

    private func applySnapshotToPublishedProperties(
        _ snap: CollectorLiveSnapshot,
        forceDerivedRefresh: Bool = false,
        precomputedTopProcs: [LiveProcessRateItem]? = nil
    ) {
        let topProcs = precomputedTopProcs ?? (isPopoverVisible ? buildLiveTopProcesses(from: snap) : nil)
        live.applyTick(
            totalUp: snap.totalUpRate,
            totalDown: snap.totalDownRate,
            wanUp: snap.wanUpRate,
            wanDown: snap.wanDownRate,
            lanUp: snap.lanUpRate,
            lanDown: snap.lanDownRate,
            history: snap.rateHistory,
            topProcesses: topProcs,
            sessionUp: pendingSessionUpBytes,
            sessionDown: pendingSessionDownBytes,
            connectionsCount: snap.activeConnections.count
        )

        if isUserIdle != snap.isUserIdle { isUserIdle = snap.isUserIdle }
        if activeLocation != snap.activeLocation { activeLocation = snap.activeLocation }
        if networkSummary != snap.networkSummary {
            let oldSummary = networkSummary
            networkSummary = snap.networkSummary
            if !oldSummary.interfaceName.isEmpty && oldSummary.interfaceName != "—" {
                let oldDesc = "\(oldSummary.networkTitle) (\(oldSummary.interfaceName) · \(oldSummary.localIP))"
                let newDesc = "\(snap.networkSummary.networkTitle) (\(snap.networkSummary.interfaceName) · \(snap.networkSummary.localIP))"
                if oldDesc != newDesc {
                    NetworkActivityLogStore.shared.record(
                        category: .networkChange,
                        severity: .info,
                        title: "网络环境变化 · \(snap.networkSummary.networkTitle)",
                        detail: "从 \(oldDesc) 切换至 \(newDesc)",
                        dedupeWindowSeconds: 15
                    )
                }
            }
        }
        if nettopAvailable != snap.nettopAvailable { nettopAvailable = snap.nettopAvailable }
        if selectedDashboardSection == .settings && cumulative64 != snap.cumulative64 {
            cumulative64 = snap.cumulative64
        } else if cumulative64.isEmpty {
            cumulative64 = snap.cumulative64
        }
        if bootTime != snap.bootTime { bootTime = snap.bootTime }
        if sinceDate != snap.sinceDate { sinceDate = snap.sinceDate }
        if ongoingEvent != snap.ongoingEvent { ongoingEvent = snap.ongoingEvent }
        if (isDashboardVisible && (selectedDashboardSection == .connections || selectedDashboardSection == .apps))
            || activeConnections.isEmpty || snap.activeConnections.isEmpty {
            let capped = Array(snap.activeConnections.prefix(250))
            if activeConnections != capped {
                activeConnections = capped
            }
        }

        let needsDerivedForVisibleUI = isPopoverVisible || (isDashboardVisible && selectedDashboardSection == .overview)
        let nowTs = snap.timestamp.timeIntervalSince1970
        let curPend = filteredPendingBucket(from: snap)
        let eventChanged = snap.ongoingEvent != lastDerivedOngoingEvent
        let shouldRecomputeDerived = forceDerivedRefresh
            || eventChanged
            || allTodayRealApps.isEmpty
            || (needsDerivedForVisibleUI && curPend != lastDerivedPendingToday && (nowTs - lastDerivedRefreshTimestamp >= 6.0))

        if shouldRecomputeDerived {
            lastDerivedPendingToday = curPend
            lastDerivedOngoingEvent = snap.ongoingEvent
            lastDerivedRefreshTimestamp = nowTs
            recomputeLiveDerivedPublishedState(updateLiveTopProcesses: false)
        }
    }

    func refreshAggregatedStatsAsync(now: Date = Date()) {
        aggQueryGeneration &+= 1
        let queryGen = aggQueryGeneration
        let startDay = settings.billingStartDay
        let locFilter = locationFilter
        let overrides = settings.appCategoryOverrides
        let ongoingIdAtQueryStart = ongoingEvent?.id

        let apply: @MainActor @Sendable (Database.AggregatedDashboardDBSnapshot) -> Void = { [weak self] dbSnap in
            guard let self, self.aggQueryGeneration == queryGen else { return }
            self.awaitingCommittedTotals = false
            self.lastDBRefreshDayKey = dbSnap.dayKey
            self.knownLocations = dbSnap.locations
            self.dbTodayBase = dbSnap.todayBase
            self.dbTodayProcsBase = dbSnap.todayProcsBase
            self.dbTodayProxyAttrBase = dbSnap.todayProxyAttrBase
            self.yesterdaySamePeriodBucket = dbSnap.yesterdaySamePeriod
            self.dbMonthBase = dbSnap.monthBase
            self.dbCycleBase = dbSnap.cycleBase
            self.dbLast7DaysBase = dbSnap.last7DaysBase
            self.dbLast30DaysBase = dbSnap.last30DaysBase
            self.dbPrior7DaysAvgWanUp = dbSnap.prior7DaysAvgWanUp
            self.dbPrior7DaysAvgWanDown = dbSnap.prior7DaysAvgWanDown
            self.dbPrior7DaysActive = dbSnap.prior7DaysActiveDays
            self.dbPrior7DaysUploadNames = dbSnap.prior7DaysUploadAppNames
            self.prior7DaysTrafficApps = dbSnap.prior7DaysTrafficApps
            self.todayEventsCount = dbSnap.todayEventsCount
            self.dbSnapshotCapturedOngoingId = (dbSnap.todayEventsCount > 0) ? (ongoingIdAtQueryStart ?? self.ongoingEvent?.id) : nil
            self.todayDestinationsCount = dbSnap.todayDestinationsCount
            self.dbFlushGeneration &+= 1

            let cal = Calendar.autoupdatingCurrent
            let curHourTs = TimeBucket.startOfHour(now, calendar: cal)
            let pendingToday = self.filteredPendingBucket(from: self.latestSnapshot)

            let dayHours = TimeBucket.hoursInDay(now, calendar: cal)
            var hPoints: [HourlyTrafficPoint] = []
            hPoints.reserveCapacity(dayHours.count)
            for (hTs, label) in dayHours {
                var b = dbSnap.todayHourlyMap[hTs] ?? TrafficBucket()
                if hTs == curHourTs {
                    b.add(pendingToday)
                }
                hPoints.append(HourlyTrafficPoint(
                    hourTs: hTs,
                    hourLabel: label,
                    bucket: b
                ))
            }
            self.todayHourlyPoints = hPoints

            let monthRange = TimeBucket.startOfMonth(now, calendar: cal)
            var dayBuckets: [String: (ts: Int, b: TrafficBucket)] = [:]
            var dCursor = monthRange.start
            while dCursor <= now {
                let k = Fmt.dayKeyFormatter.string(from: dCursor)
                dayBuckets[k] = (TimeBucket.startOfDay(dCursor, calendar: cal), TrafficBucket())
                dCursor = cal.date(byAdding: .day, value: 1, to: dCursor) ?? now.addingTimeInterval(86400)
            }
            for (hTs, b) in dbSnap.monthHourlyMap {
                let k = Fmt.dayKeyFormatter.string(from: Date(timeIntervalSince1970: TimeInterval(hTs)))
                if var entry = dayBuckets[k] {
                    entry.b.add(b)
                    dayBuckets[k] = entry
                }
            }
            if var entry = dayBuckets[dbSnap.dayKey] {
                entry.b.add(pendingToday)
                dayBuckets[dbSnap.dayKey] = entry
            }
            self.monthDailyPoints = dayBuckets.keys.sorted().compactMap { k in
                guard let entry = dayBuckets[k] else { return nil }
                return PeriodTrafficRow(
                    key: k,
                    label: String(k.dropFirst(5)),
                    startTs: entry.ts,
                    bucket: entry.b
                )
            }

            self.recomputeLiveDerivedPublishedState()
        }

        db.fetchDashboardSnapshotAsync(
            now: now,
            billingStartDay: startDay,
            locationFilter: locFilter,
            categoryOverrides: overrides
        ) { [collector] dbSnap in
            // 并发提交若已发生，先处理其快照并推进查询代数，丢弃跨越提交的旧查询。
            collector.afterPendingWrites { apply(dbSnap) }
        }
    }

    private func recomputeLiveDerivedPublishedState(updateLiveTopProcesses: Bool = true) {
        // 让上次完整的显示值保留到新基线到达，避免短暂遗漏刚清空的待写量。
        guard !awaitingCommittedTotals else { return }
        let pendToday = filteredPendingBucket(from: latestSnapshot)
        let pendProcs = filteredPendingProcs(from: latestSnapshot)
        let pendAttrs = filteredPendingProxyAttrs(from: latestSnapshot)

        todayBucket = mergedBucket(base: dbTodayBase, pending: pendToday)
        currentMonthBucket = mergedBucket(base: dbMonthBase, pending: pendToday)
        billingCycleBucket = mergedBucket(base: dbCycleBase, pending: pendToday)
        last7DaysBucket = mergedBucket(base: dbLast7DaysBase, pending: pendToday)
        last30DaysBucket = mergedBucket(base: dbLast30DaysBase, pending: pendToday)

        let liveAttrs = mergedProxyAttributions(base: dbTodayProxyAttrBase, pending: pendAttrs)
        todayProxyAttributions = liveAttrs

        let ranked = buildRealAppRankings(
            baseProcs: dbTodayProcsBase,
            pendingProcs: pendProcs,
            proxyAttrs: liveAttrs
        )
        let realRankedApps = ranked.byUpload
        allTodayRealApps = realRankedApps
        topWanUploadApps = Array(realRankedApps.prefix(20))
        topWanDownloadApps = Array(ranked.byDownload.prefix(20))

        if updateLiveTopProcesses, let snap = latestSnapshot {
            liveTopProcesses = buildLiveTopProcesses(from: snap)
        }

        // 计算按应用分类的今日公网上传/下载汇总（B3.4 & A5）
        var catMap: [AppCategory: UInt64] = [:]
        var catDownMap: [AppCategory: UInt64] = [:]
        for app in ranked.byUpload where app.wanUp > 0 {
            let cat = AppCategoryCatalog.classify(
                process: app.process,
                displayName: app.displayName,
                bundleId: app.bundleId,
                overrides: settings.appCategoryOverrides
            )
            catMap[cat, default: 0] &+= app.wanUp
        }
        for app in ranked.byDownload where app.wanDown > 0 {
            let cat = AppCategoryCatalog.classify(
                process: app.process,
                displayName: app.displayName,
                bundleId: app.bundleId,
                overrides: settings.appCategoryOverrides
            )
            catDownMap[cat, default: 0] &+= app.wanDown
        }
        todayCategoryBreakdown = catMap.map { ($0.key, $0.value) }.sorted { $0.wanUp > $1.wanUp }
        todayCategoryDownBreakdown = catDownMap.map { ($0.key, $0.value) }.sorted { $0.wanDown > $1.wanDown }

        // 标记近 7 日未出现过、今日首次产生 ≥ 1 MB 公网上传的新冒头应用（需至少有 1 天历史基线，排除代理核心自身残差行，避免首装满屏全标或代理残差误标）
        if dbPrior7DaysActive >= 1 && !dbPrior7DaysUploadNames.isEmpty {
            var newlySeen: Set<String> = []
            for app in realRankedApps where app.wanUp >= 1_000_000 {
                if ProxyDetector.isProxyCore(app.process) || app.displayName.contains("代理自身") {
                    continue
                }
                if !dbPrior7DaysUploadNames.contains(app.displayName) && !dbPrior7DaysUploadNames.contains(app.process) {
                    newlySeen.insert(app.displayName)
                }
            }
            firstSeenUploadAppNames = newlySeen
        } else {
            firstSeenUploadAppNames = []
        }

        // A1 评估今日上下行双维洞察结论
        dailyInsight = InsightsEngine.evaluate(
            today: todayBucket,
            todayHourly: todayHourlyPoints,
            topRealApps: realRankedApps,
            allTodayApps: realRankedApps,
            prior7DaysAvgWanUp: dbPrior7DaysAvgWanUp,
            prior7DaysAvgWanDown: dbPrior7DaysAvgWanDown,
            prior7DaysActiveDays: dbPrior7DaysActive,
            prior7DaysKnownUploadApps: dbPrior7DaysUploadNames,
            todayEventsCount: effectiveTodayEventsCount,
            isHotspotActive: isHotspotActive,
            sessionUpBytes: pendingSessionUpBytes,
            sessionDownBytes: pendingSessionDownBytes
        )
    }

    private func mergedBucket(base: TrafficBucket, pending: TrafficBucket) -> TrafficBucket {
        var out = base
        out.add(pending)
        return out
    }

    private func mergedProxyAttributions(
        base: [ProxyAttributionRow],
        pending: [String: Database.ProxyAttributionRecord]
    ) -> [ProxyAttributionRow] {
        var map: [String: ProxyAttributionRow] = [:]
        for r in base {
            let key = "\(r.proxyProcess)|\(r.displayName)"
            if var cur = map[key] {
                cur.estWanUp &+= r.estWanUp
                cur.estWanDown &+= r.estWanDown
                cur.estIdleWanUp &+= r.estIdleWanUp
                if cur.bundleId.isEmpty && !r.bundleId.isEmpty { cur.bundleId = r.bundleId }
                if cur.path.isEmpty && !r.path.isEmpty { cur.path = r.path }
                if !r.trendSparkline.isEmpty {
                    if cur.trendSparkline.count == r.trendSparkline.count {
                        for i in 0..<r.trendSparkline.count { cur.trendSparkline[i] += r.trendSparkline[i] }
                    } else if cur.trendSparkline.isEmpty {
                        cur.trendSparkline = r.trendSparkline
                    }
                }
                map[key] = cur
            } else {
                map[key] = r
            }
        }
        for (_, rec) in pending {
            let disp = AppResolver.shared.displayName(for: rec.appProcess, bundleId: rec.bundleId, path: rec.path)
            let key = "\(rec.proxyProcess)|\(disp)"
            let pendSignal = Double(rec.estWanUp > 0 ? rec.estWanUp : rec.estWanDown)
            if var cur = map[key] {
                cur.estWanUp &+= rec.estWanUp
                cur.estWanDown &+= rec.estWanDown
                cur.estIdleWanUp &+= rec.estIdleWanUp
                if cur.bundleId.isEmpty && !rec.bundleId.isEmpty { cur.bundleId = rec.bundleId }
                if cur.path.isEmpty && !rec.path.isEmpty { cur.path = rec.path }
                if cur.trendSparkline.count < 8 {
                    cur.trendSparkline = Array(repeating: 0.0, count: 8)
                }
                cur.trendSparkline[7] += pendSignal
                map[key] = cur
            } else {
                var spark = Array(repeating: 0.0, count: 8)
                spark[7] = pendSignal
                map[key] = ProxyAttributionRow(
                    proxyProcess: rec.proxyProcess,
                    appProcess: rec.appProcess,
                    displayName: disp,
                    bundleId: rec.bundleId,
                    path: rec.path,
                    estWanUp: rec.estWanUp,
                    estWanDown: rec.estWanDown,
                    estIdleWanUp: rec.estIdleWanUp,
                    trendSparkline: spark
                )
            }
        }
        return map.values.sorted { $0.estWanUp > $1.estWanUp }
    }

    private func buildRealAppRankings(
        baseProcs: [AppUsageRow],
        pendingProcs: [String: Database.ProcessDeltaRecord],
        proxyAttrs: [ProxyAttributionRow]
    ) -> (byUpload: [AppUsageRow], byDownload: [AppUsageRow]) {
        var combinedRaw: [AppUsageRow] = baseProcs
        combinedRaw.reserveCapacity(baseProcs.count + pendingProcs.count)
        for (proc, rec) in pendingProcs {
            let disp = AppResolver.shared.displayName(for: proc, bundleId: rec.bundleId, path: rec.path)
            let cat = AppCategoryCatalog.classify(
                process: proc,
                displayName: disp,
                bundleId: rec.bundleId,
                overrides: settings.appCategoryOverrides
            )
            combinedRaw.append(AppUsageRow(
                process: proc,
                memberProcesses: [proc],
                displayName: disp,
                bundleId: rec.bundleId,
                path: rec.path,
                category: cat,
                wanUp: rec.wanUp,
                wanDown: rec.wanDown,
                lanUp: rec.lanUp,
                lanDown: rec.lanDown,
                idleWanUp: rec.idleWanUp
            ))
        }
        let merged = ProxyAttributionEngine.merge(
            rawProcs: combinedRaw,
            proxyAttrs: proxyAttrs,
            overrides: settings.appCategoryOverrides
        )
        return (merged.byUpload, merged.byDownload)
    }

    private func buildLiveTopProcesses(from snap: CollectorLiveSnapshot) -> [LiveProcessRateItem] {
        var byDisplay: [String: LiveProcessRateItem] = [:]

        // 1. 统计代理内核自身的实时物理吞吐上限，防止异步采样的客户端速率总和超过物理出口
        var proxyCoreUp: Double = 0
        var proxyCoreDown: Double = 0
        var sampleProxyConn: ActiveConnection? = nil
        for conn in snap.activeConnections where ProxyDetector.isProxyCore(conn.process) {
            proxyCoreUp += conn.upRate
            proxyCoreDown += conn.downRate
            if sampleProxyConn == nil { sampleProxyConn = conn }
        }
        let maxProxyCapUp = max(proxyCoreUp, snap.wanUpRate)
        let maxProxyCapDown = max(proxyCoreDown, snap.wanDownRate)

        // 2. 聚合非代理核心的直接物理连接实时速率
        for conn in snap.activeConnections where !ProxyDetector.isProxyCore(conn.process) {
            guard conn.upRate > 0.5 || conn.downRate > 0.5 else { continue }
            if var cur = byDisplay[conn.displayName] {
                cur.upRate += conn.upRate
                cur.downRate += conn.downRate
                byDisplay[conn.displayName] = cur
            } else {
                byDisplay[conn.displayName] = LiveProcessRateItem(
                    process: conn.process,
                    displayName: conn.displayName,
                    bundleId: conn.bundleId,
                    path: conn.path,
                    upRate: conn.upRate,
                    downRate: conn.downRate,
                    isProxied: false
                )
            }
        }

        // 3. 合入经本地代理转发的客户端实时速率（按内核实际出口速率上限等比钳制，避免速率虚高）
        let activeProxiedItems = snap.liveProxiedClientRates.filter { $0.upRate > 0.5 || $0.downRate > 0.5 }
        let rawProxiedUpSum = activeProxiedItems.reduce(0.0) { $0 + $1.upRate }
        let rawProxiedDownSum = activeProxiedItems.reduce(0.0) { $0 + $1.downRate }
        let scaleUp = (rawProxiedUpSum > maxProxyCapUp && rawProxiedUpSum > 0 && maxProxyCapUp > 0) ? (maxProxyCapUp / rawProxiedUpSum) : 1.0
        let scaleDown = (rawProxiedDownSum > maxProxyCapDown && rawProxiedDownSum > 0 && maxProxyCapDown > 0) ? (maxProxyCapDown / rawProxiedDownSum) : 1.0

        var proxiedUpSum: Double = 0
        var proxiedDownSum: Double = 0
        for pItem in activeProxiedItems {
            let effUp = pItem.upRate * scaleUp
            let effDown = pItem.downRate * scaleDown
            proxiedUpSum += effUp
            proxiedDownSum += effDown
            if var cur = byDisplay[pItem.displayName] {
                cur.upRate += effUp
                cur.downRate += effDown
                cur.isProxied = true
                byDisplay[pItem.displayName] = cur
            } else {
                var clamped = pItem
                clamped.upRate = effUp
                clamped.downRate = effDown
                byDisplay[pItem.displayName] = clamped
            }
        }

        // 4. 若代理核心自身有未被客户端覆盖的剩余实时速率，作为残差补充
        let remUp = max(0, proxyCoreUp - proxiedUpSum)
        let remDown = max(0, proxyCoreDown - proxiedDownSum)
        if (remUp > 10 || remDown > 10), let pc = sampleProxyConn {
            let disp = proxiedUpSum + proxiedDownSum > 10 ? "\(pc.displayName)（代理自身）" : pc.displayName
            byDisplay["proxy::\(pc.process)"] = LiveProcessRateItem(
                process: pc.process,
                displayName: disp,
                bundleId: pc.bundleId,
                path: pc.path,
                upRate: remUp,
                downRate: remDown,
                isProxied: false
            )
        }

        var activeList = byDisplay.values.sorted { $0.totalRate > $1.totalRate }

        // 4. 若当前瞬时活跃传输进程不足上限，像 iStat Menus 一样按活跃套接字与今日流量补齐驻留网络进程（0 B/s），避免多行模式下大片空白
        if activeList.count < 20 {
            var seenNames = Set(activeList.map(\.displayName))
            var standbyByDisplay: [String: (item: LiveProcessRateItem, weight: UInt64)] = [:]

            for conn in snap.activeConnections where !seenNames.contains(conn.displayName) {
                let w = conn.totalBytesOut &+ conn.totalBytesIn
                if var cur = standbyByDisplay[conn.displayName] {
                    cur.weight &+= w
                    standbyByDisplay[conn.displayName] = cur
                } else {
                    let item = LiveProcessRateItem(
                        process: conn.process,
                        displayName: conn.displayName,
                        bundleId: conn.bundleId,
                        path: conn.path,
                        upRate: 0,
                        downRate: 0,
                        isProxied: false
                    )
                    standbyByDisplay[conn.displayName] = (item, w)
                }
            }

            let sortedStandby = standbyByDisplay.values.sorted { a, b in
                if a.weight != b.weight { return a.weight > b.weight }
                return a.item.displayName < b.item.displayName
            }
            for entry in sortedStandby {
                guard activeList.count < 20 else { break }
                seenNames.insert(entry.item.displayName)
                activeList.append(entry.item)
            }

            if activeList.count < 20 {
                for app in allTodayRealApps where !seenNames.contains(app.displayName) {
                    guard activeList.count < 20 else { break }
                    seenNames.insert(app.displayName)
                    activeList.append(LiveProcessRateItem(
                        process: app.process,
                        displayName: app.displayName,
                        bundleId: app.bundleId,
                        path: app.path,
                        upRate: 0,
                        downRate: 0,
                        isProxied: app.isProxiedEstimate
                    ))
                }
            }
        }

        return Array(activeList.prefix(20))
    }

    func openDashboard(section: DashboardSection = .overview, focusProcess: String? = nil) {
        selectedDashboardSection = section
        if let focusProcess {
            focusedAppProcess = focusProcess
        }
        onOpenDashboardRequested?(section, focusProcess)
    }

    // MARK: - 单次网络连接会话流量计 & 手机热点防偷跑辅助

    private static func sessionCounters(_ snap: CollectorLiveSnapshot) -> (up: UInt64, down: UInt64) {
        if let sampled = snap.sampledTraffic { return (sampled.obytes, sampled.ibytes) }
        var u: UInt64 = 0
        var d: UInt64 = 0
        for (iface, st) in snap.cumulative64 where Counters.isCounted(iface) {
            u &+= st.obytes
            d &+= st.ibytes
        }
        return (u, d)
    }

    var currentSessionUpBytes: UInt64 { pendingSessionUpBytes }
    var currentSessionDownBytes: UInt64 { pendingSessionDownBytes }

    private func updateSessionAndHotspotState(
        from snap: CollectorLiveSnapshot,
        precomputedTopProcs: [LiveProcessRateItem]? = nil
    ) {
        let loc = snap.activeLocation
        let net = snap.networkSummary
        let hotspotDetected = loc.name.contains("热点")
            || loc.ssid.localizedCaseInsensitiveContains("iphone")
            || loc.ssid.localizedCaseInsensitiveContains("android")
            || loc.ssid.localizedCaseInsensitiveContains("hotspot")
            || net.localIP.hasPrefix("172.20.10.")
            || net.interfaceName.hasPrefix("pdp_ip")

        if isHotspotActive != hotspotDetected {
            isHotspotActive = hotspotDetected
        }

        let cum = Self.sessionCounters(snap)
        if loc.locationId == "loc_offline" {
            // 离线时分离清空连接触发状态，确保断开后重连同一 Wi-Fi 能再次触发自动化规则（修复 #20）
            if !lastConnectedAutoRuleLocationId.isEmpty {
                lastConnectedAutoRuleLocationId = ""
                networkControl.handleActiveNetworkContext(ssid: "", isHotspot: false, interfaceName: "")
            }
        } else if loc.locationId != sessionLocationId {
            sessionLocationId = loc.locationId
            lastConnectedAutoRuleLocationId = loc.locationId
            sessionID &+= 1
            sessionStartedAt = snap.timestamp
            sessionBaselineUp = cum.up
            sessionBaselineDown = cum.down
            sessionCarryUpBytes = 0
            sessionCarryDownBytes = 0
            sessionLastRawUp = cum.up
            sessionLastRawDown = cum.down
            pendingSessionUpBytes = 0
            pendingSessionDownBytes = 0
            networkControl.handleActiveNetworkContext(
                ssid: loc.ssid,
                isHotspot: hotspotDetected,
                interfaceName: net.interfaceName
            )
        } else {
            if lastConnectedAutoRuleLocationId != loc.locationId {
                lastConnectedAutoRuleLocationId = loc.locationId
                networkControl.handleActiveNetworkContext(
                    ssid: loc.ssid,
                    isHotspot: hotspotDetected,
                    interfaceName: net.interfaceName
                )
            }
            if let bUp = sessionBaselineUp, let bDown = sessionBaselineDown {
                // 若会话期间 USB 扩展坞网卡拔插导致总累计回退，锁定已累积字节并重置新基线，保证会话流量单调不倒退
                if cum.up < sessionLastRawUp {
                    sessionCarryUpBytes = pendingSessionUpBytes
                    sessionBaselineUp = cum.up
                }
                if cum.down < sessionLastRawDown {
                    sessionCarryDownBytes = pendingSessionDownBytes
                    sessionBaselineDown = cum.down
                }
                let effBUp = sessionBaselineUp ?? bUp
                let effBDown = sessionBaselineDown ?? bDown
                pendingSessionUpBytes = sessionCarryUpBytes &+ (cum.up >= effBUp ? (cum.up - effBUp) : 0)
                pendingSessionDownBytes = sessionCarryDownBytes &+ (cum.down >= effBDown ? (cum.down - effBDown) : 0)
                sessionLastRawUp = cum.up
                sessionLastRawDown = cum.down
            } else {
                sessionBaselineUp = cum.up
                sessionBaselineDown = cum.down
                sessionLastRawUp = cum.up
                sessionLastRawDown = cum.down
            }
        }

        if hotspotDetected {
            let shouldScanHogs = isPopoverVisible || isDashboardVisible || (snap.totalUpRate + snap.totalDownRate >= 200_000) || hotspotHogCandidate != nil
            guard shouldScanHogs else { return }
            let procs = precomputedTopProcs ?? buildLiveTopProcesses(from: snap)
            let candidates = procs.filter { item in
                guard item.totalRate >= 250_000 else { return false }
                if item.process == "NetMeter" || ProxyDetector.isProxyCore(item.process) { return false }
                let cat = AppCategoryCatalog.classify(
                    process: item.process,
                    displayName: item.displayName,
                    bundleId: item.bundleId,
                    overrides: settings.appCategoryOverrides
                )
                // 云同步、系统更新/守护进程满 250 KB/s 即预警；普通应用满 800 KB/s 提示
                if cat == .cloudSync || cat == .systemService || item.process == "softwareupdated" {
                    return true
                }
                return item.totalRate >= 800_000
            }
            if hotspotHogCandidate != candidates.first {
                hotspotHogCandidate = candidates.first
            }
        } else if hotspotHogCandidate != nil {
            hotspotHogCandidate = nil
        }
    }

    func resetCurrentSessionMeter() {
        if let snap = latestSnapshot {
            let cum = Self.sessionCounters(snap)
            sessionBaselineUp = cum.up
            sessionBaselineDown = cum.down
            sessionLastRawUp = cum.up
            sessionLastRawDown = cum.down
        }
        sessionCarryUpBytes = 0
        sessionCarryDownBytes = 0
        sessionID &+= 1
        sessionStartedAt = Date()
        pendingSessionUpBytes = 0
        pendingSessionDownBytes = 0
        sessionUpBytes = 0
        sessionDownBytes = 0
    }

    var onResetAlertStateRequested: (() -> Void)?

    /// 清空全部统计成功后，同步清空所有内存曲线、活跃进程、会话计数与告警瞬时态，杜绝旧数据残影
    func resetRuntimeUIAfterClear() {
        resetCurrentSessionMeter()
        sinceDate = Date()
        isUploadAlertActive = false
        ongoingEvent = nil
        dbSnapshotCapturedOngoingId = nil
        hotspotHogCandidate = nil
        firstSeenUploadAppNames = []
        prior7DaysTrafficApps = nil
        activeConnections = []
        activeConnectionsCount = 0
        live.applyTick(
            totalUp: 0,
            totalDown: 0,
            wanUp: 0,
            wanDown: 0,
            lanUp: 0,
            lanDown: 0,
            history: [],
            topProcesses: [],
            sessionUp: 0,
            sessionDown: 0
        )
        menuUpRate = 0
        menuDownRate = 0
        menuWanUpRate = 0
        menuRateHistory = []
        onResetAlertStateRequested?()
        onMenuBarNeedsRefresh?()
    }

    @discardableResult
    func quitProcessGracefully(_ item: LiveProcessRateItem) -> Bool {
        if !item.bundleId.isEmpty {
            let running = NSRunningApplication.runningApplications(withBundleIdentifier: item.bundleId)
            var terminatedAny = false
            for app in running where app.processIdentifier != ProcessInfo.processInfo.processIdentifier {
                if app.terminate() { terminatedAny = true }
            }
            if terminatedAny { return true }
        }
        if let conn = latestSnapshot?.activeConnections.first(where: { $0.process == item.process || $0.displayName == item.displayName }),
           let pid = conn.pid, pid > 1 {
            let exp = !conn.path.isEmpty ? conn.path : conn.process
            return ListeningPortsScanner.terminateProcess(pid: pid, force: false, expectedNameOrPath: exp)
        }
        return false
    }
}
