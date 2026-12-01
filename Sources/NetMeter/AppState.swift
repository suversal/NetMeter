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
        sessionDown: UInt64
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
    let networkDoctor = NetworkDoctorService()
    @Published var requestedToolboxTab: ToolboxPageView.ToolKind? = nil
    private var geoBadgesCancellable: AnyCancellable? = nil
    private var speedTestCancellable: AnyCancellable? = nil
    private var deadProxyCancellable: AnyCancellable? = nil

    @Published var settings: AppSettingsData {
        didSet {
            guard settings != oldValue else { return }
            DS.activePalette = settings.accentPalette
            Fmt.activeBandwidthUnit = settings.bandwidthUnit
            diagnostics.configure(preset: settings.pingPreset, customHost: settings.customPingHost)
            db.saveSettings(settings)
            collector.updateSettings(settings)
            refreshAggregatedStatsAsync()
            onMenuBarNeedsRefresh?()
            onHotKeySettingsChanged?()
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
            if isPopoverVisible && !oldValue {
                applyLatestSnapshotToPublishedUI(forceDerivedRefresh: true)
                networkControl.refreshAllAsync(preferredBSD: networkSummary.interfaceName)
            }
        }
    }

    var isDashboardVisible: Bool = false {
        didSet {
            if isDashboardVisible && !oldValue {
                applyLatestSnapshotToPublishedUI(forceDerivedRefresh: true)
                networkControl.refreshAllAsync(preferredBSD: networkSummary.interfaceName)
                collector.flushPendingAsync { [weak self] in
                    self?.refreshAggregatedStatsAsync()
                }
            }
        }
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
    @Published var nettopAvailable: Bool = true
    @Published var cumulative64: [String: IfStat] = [:]
    @Published var bootTime: Int = Counters.bootTime()
    @Published var sinceDate: Date = Date()

    // 统计与洞察（受顶部位置切换器过滤）
    @Published var todayBucket: TrafficBucket = TrafficBucket()
    @Published var yesterdaySamePeriodBucket: TrafficBucket = TrafficBucket()
    @Published var currentMonthBucket: TrafficBucket = TrafficBucket()
    @Published var billingCycleBucket: TrafficBucket = TrafficBucket()
    @Published var topWanUploadApps: [AppUsageRow] = []
    @Published var topWanDownloadApps: [AppUsageRow] = []
    @Published var allTodayRealApps: [AppUsageRow] = []
    @Published var todayCategoryBreakdown: [(category: AppCategory, wanUp: UInt64)] = []
    @Published var todayProxyAttributions: [ProxyAttributionRow] = []
    @Published var todayHourlyPoints: [HourlyTrafficPoint] = []
    @Published var monthDailyPoints: [PeriodTrafficRow] = []
    @Published var dailyInsight: DailyInsightSummary = DailyInsightSummary()
    @Published var ongoingEvent: UploadEventRecord? = nil

    // 侧边栏徽标计数与数据库落盘递增通知（修复 V8：避免子页面每 2 秒随实时数据包重查 SQLite）
    @Published var todayEventsCount: Int = 0
    @Published var todayDestinationsCount: Int = 0
    @Published var activeConnectionsCount: Int = 0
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
    @Published var sharedSearchText: String = ""
    @Published var searchFocusTrigger: Int = 0
    @Published var isCommandPalettePresented: Bool = false
    @Published var focusedAppProcess: String? = nil
    @Published var dashboardWindowWidth: CGFloat = 1180
    @Published var connectionsViewMode: ConnectionsViewMode = .activeSockets

    // 手机热点防偷跑看门狗、单次连接会话记账与新外联标记
    @Published var isHotspotActive: Bool = false
    @Published var sessionStartedAt: Date = Date()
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
    private var sessionBaselineUp: UInt64? = nil
    private var sessionBaselineDown: UInt64? = nil

    var onMenuBarNeedsRefresh: (() -> Void)?
    var onPopoverSizeNeedsRefresh: (() -> Void)?
    var onOpenDashboardRequested: ((DashboardSection, String?) -> Void)?
    var onAlertCheckRequested: ((Double, TrafficBucket, TrafficBucket) -> Void)?
    var onHotKeySettingsChanged: (() -> Void)?

    private var dbTodayBase = TrafficBucket()
    private var dbMonthBase = TrafficBucket()
    private var dbCycleBase = TrafficBucket()
    private var dbTodayProcsBase: [AppUsageRow] = []
    private var dbTodayProxyAttrBase: [ProxyAttributionRow] = []
    private var dbPrior7DaysAvgWanUp: UInt64 = 0
    private var dbPrior7DaysActive: Int = 0
    private var dbPrior7DaysUploadNames: Set<String> = []
    private var latestSnapshot: CollectorLiveSnapshot?
    private var lastDBRefreshDayKey: String = ""
    private var lastDerivedPendingToday = TrafficBucket()
    private var lastDerivedOngoingEvent: UploadEventRecord? = nil
    private var lastDerivedRefreshTimestamp: TimeInterval = 0
    private var pendingSessionUpBytes: UInt64 = 0
    private var pendingSessionDownBytes: UInt64 = 0

    init(db: Database) {
        let loadedSettings = db.loadSettings()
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
                self.geoBadgesVersionTick &+= 1
            }
        self.speedTestCancellable = self.speedTest.objectWillChange.sink { [weak self] _ in
            guard let self, self.isDashboardVisible && self.selectedDashboardSection == .overview else { return }
            self.objectWillChange.send()
        }
        self.deadProxyCancellable = self.networkControl.$deadProxyAlert
            .removeDuplicates()
            .sink { [weak self] _ in
                guard let self, self.isDashboardVisible else { return }
                self.objectWillChange.send()
            }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let info = NetworkInfoReader.current()
            DispatchQueue.main.async {
                if self?.networkSummary == .placeholder {
                    self?.networkSummary = info
                }
            }
        }

        ReverseDNSResolver.shared.onResolved = { [weak self] in
            DispatchQueue.main.async {
                guard let self, self.isDashboardVisible else { return }
                self.rdnsVersionTick &+= 1
            }
        }

        self.collector.onSnapshot = { [weak self] snap, didFlush in
            DispatchQueue.main.async {
                self?.handleSnapshot(snap, didFlush: didFlush)
            }
        }

        refreshAggregatedStatsAsync()
    }

    func start() {
        collector.start()
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            self?.diagnostics.refreshNetworkAndIPs(force: false)
            self?.networkControl.refreshAllAsync()
        }
    }

    func setCategoryOverride(for app: AppUsageRow, category: AppCategory?) {
        let key = !app.bundleId.isEmpty ? app.bundleId : app.displayName
        if let category {
            settings.appCategoryOverrides[key] = category
        } else {
            settings.appCategoryOverrides.removeValue(forKey: key)
        }
    }

    private func isLocationIncluded(_ locId: String) -> Bool {
        switch locationFilter {
        case .allLocations:
            return true
        case .single(let target):
            return locId == target
        case .ispCountedOnly:
            if knownLocations.isEmpty { return true }
            return knownLocations.first(where: { $0.locationId == locId })?.includeInISP ?? true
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

    private func handleSnapshot(_ snap: CollectorLiveSnapshot, didFlush: Bool) {
        latestSnapshot = snap
        diagnostics.updateDiscoveredProxyPorts(snap.discoveredProxyPorts)
        diagnostics.notifyLocalIPMaybeChanged(snap.networkSummary.localIP)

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

        let curDayKey = Fmt.dayKeyFormatter.string(from: snap.timestamp)
        if didFlush || curDayKey != lastDBRefreshDayKey {
            refreshAggregatedStatsAsync(now: snap.timestamp)
        }

        let pendToday = filteredPendingBucket(from: snap)
        let liveToday = mergedBucket(base: dbTodayBase, pending: pendToday)
        let liveCycle = mergedBucket(base: dbCycleBase, pending: pendToday)
        updateSessionAndHotspotState(from: snap)
        onAlertCheckRequested?(snap.wanUpRate, liveToday, liveCycle)

        if isPopoverVisible || isDashboardVisible {
            applySnapshotToPublishedProperties(snap, forceDerivedRefresh: didFlush)
        }
    }

    func applyLatestSnapshotToPublishedUI(forceDerivedRefresh: Bool = false) {
        if let snap = latestSnapshot {
            applySnapshotToPublishedProperties(snap, forceDerivedRefresh: forceDerivedRefresh)
        }
    }

    private func applySnapshotToPublishedProperties(_ snap: CollectorLiveSnapshot, forceDerivedRefresh: Bool = false) {
        let topProcs = isPopoverVisible ? buildLiveTopProcesses(from: snap) : nil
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
            sessionDown: pendingSessionDownBytes
        )

        if isUserIdle != snap.isUserIdle { isUserIdle = snap.isUserIdle }
        if activeLocation != snap.activeLocation { activeLocation = snap.activeLocation }
        if networkSummary != snap.networkSummary { networkSummary = snap.networkSummary }
        if nettopAvailable != snap.nettopAvailable { nettopAvailable = snap.nettopAvailable }
        if selectedDashboardSection == .settings && cumulative64 != snap.cumulative64 {
            cumulative64 = snap.cumulative64
        } else if cumulative64.isEmpty {
            cumulative64 = snap.cumulative64
        }
        if bootTime != snap.bootTime { bootTime = snap.bootTime }
        if sinceDate != snap.sinceDate { sinceDate = snap.sinceDate }
        if ongoingEvent != snap.ongoingEvent { ongoingEvent = snap.ongoingEvent }
        if activeConnectionsCount != snap.activeConnections.count {
            activeConnectionsCount = snap.activeConnections.count
        }
        if (selectedDashboardSection == .connections && isDashboardVisible) || activeConnections.isEmpty {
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
        let startDay = settings.billingStartDay
        let locFilter = locationFilter
        let overrides = settings.appCategoryOverrides

        db.fetchDashboardSnapshotAsync(
            now: now,
            billingStartDay: startDay,
            locationFilter: locFilter,
            categoryOverrides: overrides
        ) { [weak self] dbSnap in
            guard let self else { return }
            self.lastDBRefreshDayKey = dbSnap.dayKey
            self.knownLocations = dbSnap.locations
            self.dbTodayBase = dbSnap.todayBase
            self.dbTodayProcsBase = dbSnap.todayProcsBase
            self.dbTodayProxyAttrBase = dbSnap.todayProxyAttrBase
            self.yesterdaySamePeriodBucket = dbSnap.yesterdaySamePeriod
            self.dbMonthBase = dbSnap.monthBase
            self.dbCycleBase = dbSnap.cycleBase
            self.dbPrior7DaysAvgWanUp = dbSnap.prior7DaysAvgWanUp
            self.dbPrior7DaysActive = dbSnap.prior7DaysActiveDays
            self.dbPrior7DaysUploadNames = dbSnap.prior7DaysUploadAppNames
            self.todayEventsCount = dbSnap.todayEventsCount
            self.todayDestinationsCount = dbSnap.todayDestinationsCount
            self.dbFlushGeneration &+= 1

            let cal = Calendar.current
            let todayStart = TimeBucket.startOfDay(now)
            let curHourTs = TimeBucket.startOfHour(now)
            let pendingToday = self.filteredPendingBucket(from: self.latestSnapshot)

            var hPoints: [HourlyTrafficPoint] = []
            hPoints.reserveCapacity(24)
            for h in 0..<24 {
                let hTs = todayStart + h * 3600
                var b = dbSnap.todayHourlyMap[hTs] ?? TrafficBucket()
                if hTs == curHourTs {
                    b.add(pendingToday)
                }
                hPoints.append(HourlyTrafficPoint(
                    hourTs: hTs,
                    hourLabel: String(format: "%02d:00", h),
                    bucket: b
                ))
            }
            self.todayHourlyPoints = hPoints

            let monthRange = TimeBucket.startOfMonth(now)
            var dayBuckets: [String: (ts: Int, b: TrafficBucket)] = [:]
            var dCursor = monthRange.start
            while dCursor <= now {
                let k = Fmt.dayKeyFormatter.string(from: dCursor)
                dayBuckets[k] = (TimeBucket.startOfDay(dCursor), TrafficBucket())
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
    }

    private func recomputeLiveDerivedPublishedState(updateLiveTopProcesses: Bool = true) {
        let pendToday = filteredPendingBucket(from: latestSnapshot)
        let pendProcs = filteredPendingProcs(from: latestSnapshot)
        let pendAttrs = filteredPendingProxyAttrs(from: latestSnapshot)

        todayBucket = mergedBucket(base: dbTodayBase, pending: pendToday)
        currentMonthBucket = mergedBucket(base: dbMonthBase, pending: pendToday)
        billingCycleBucket = mergedBucket(base: dbCycleBase, pending: pendToday)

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

        // 计算按应用分类的今日公网上传汇总（B3.4 & A5）
        var catMap: [AppCategory: UInt64] = [:]
        for app in realRankedApps where app.wanUp > 0 {
            let cat = AppCategoryCatalog.classify(
                process: app.process,
                displayName: app.displayName,
                bundleId: app.bundleId,
                overrides: settings.appCategoryOverrides
            )
            catMap[cat, default: 0] &+= app.wanUp
        }
        todayCategoryBreakdown = catMap.map { ($0.key, $0.value) }.sorted { $0.wanUp > $1.wanUp }

        // 标记近 7 日未出现过、今日首次产生 ≥ 1 MB 公网上传的新冒头应用（需至少有 1 天历史基线，避免首装满屏全标）
        if dbPrior7DaysActive >= 1 && !dbPrior7DaysUploadNames.isEmpty {
            var newlySeen: Set<String> = []
            for app in realRankedApps where app.wanUp >= 1_000_000 {
                if !dbPrior7DaysUploadNames.contains(app.displayName) && !dbPrior7DaysUploadNames.contains(app.process) {
                    newlySeen.insert(app.displayName)
                }
            }
            firstSeenUploadAppNames = newlySeen
        } else {
            firstSeenUploadAppNames = []
        }

        // A1 评估今日洞察结论
        dailyInsight = InsightsEngine.evaluate(
            today: todayBucket,
            todayHourly: todayHourlyPoints,
            topRealApps: realRankedApps,
            allTodayApps: realRankedApps,
            prior7DaysAvgWanUp: dbPrior7DaysAvgWanUp,
            prior7DaysActiveDays: dbPrior7DaysActive,
            prior7DaysKnownUploadApps: dbPrior7DaysUploadNames,
            todayEventsCount: todayEventsCount + (ongoingEvent != nil ? 1 : 0)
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
                map[key] = cur
            } else {
                map[key] = r
            }
        }
        for (_, rec) in pending {
            let disp = AppResolver.shared.displayName(for: rec.appProcess, bundleId: rec.bundleId, path: rec.path)
            let key = "\(rec.proxyProcess)|\(disp)"
            if var cur = map[key] {
                cur.estWanUp &+= rec.estWanUp
                cur.estWanDown &+= rec.estWanDown
                cur.estIdleWanUp &+= rec.estIdleWanUp
                if cur.bundleId.isEmpty && !rec.bundleId.isEmpty { cur.bundleId = rec.bundleId }
                if cur.path.isEmpty && !rec.path.isEmpty { cur.path = rec.path }
                map[key] = cur
            } else {
                map[key] = ProxyAttributionRow(
                    proxyProcess: rec.proxyProcess,
                    appProcess: rec.appProcess,
                    displayName: disp,
                    bundleId: rec.bundleId,
                    path: rec.path,
                    estWanUp: rec.estWanUp,
                    estWanDown: rec.estWanDown,
                    estIdleWanUp: rec.estIdleWanUp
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
        var rawByKey: [String: AppUsageRow] = [:]
        rawByKey.reserveCapacity(baseProcs.count + pendingProcs.count)
        for r in baseProcs {
            let key = ProxyDetector.isProxyCore(r.process) ? "proxy::\(r.process)" : "app::\(r.displayName)"
            if var cur = rawByKey[key] {
                cur.wanUp &+= r.wanUp
                cur.wanDown &+= r.wanDown
                cur.lanUp &+= r.lanUp
                cur.lanDown &+= r.lanDown
                cur.idleWanUp &+= r.idleWanUp
                rawByKey[key] = cur
            } else {
                rawByKey[key] = r
            }
        }
        for (proc, rec) in pendingProcs {
            let disp = AppResolver.shared.displayName(for: proc, bundleId: rec.bundleId, path: rec.path)
            let key = ProxyDetector.isProxyCore(proc) ? "proxy::\(proc)" : "app::\(disp)"
            if var cur = rawByKey[key] {
                cur.wanUp &+= rec.wanUp
                cur.wanDown &+= rec.wanDown
                cur.lanUp &+= rec.lanUp
                cur.lanDown &+= rec.lanDown
                cur.idleWanUp &+= rec.idleWanUp
                if cur.bundleId.isEmpty && !rec.bundleId.isEmpty { cur.bundleId = rec.bundleId }
                if cur.path.isEmpty && !rec.path.isEmpty { cur.path = rec.path }
                rawByKey[key] = cur
            } else {
                let cat = AppCategoryCatalog.classify(process: proc, displayName: disp, bundleId: rec.bundleId, overrides: settings.appCategoryOverrides)
                rawByKey[key] = AppUsageRow(
                    process: proc,
                    displayName: disp,
                    bundleId: rec.bundleId,
                    path: rec.path,
                    category: cat,
                    wanUp: rec.wanUp,
                    wanDown: rec.wanDown,
                    lanUp: rec.lanUp,
                    lanDown: rec.lanDown,
                    idleWanUp: rec.idleWanUp
                )
            }
        }

        var sharedAppsMap: [String: AppUsageRow] = [:]
        sharedAppsMap.reserveCapacity(rawByKey.count)
        var proxyCores: [AppUsageRow] = []
        for (_, row) in rawByKey {
            if ProxyDetector.isProxyCore(row.process) {
                proxyCores.append(row)
            } else {
                sharedAppsMap[row.displayName] = row
            }
        }

        var attributedUpSumByProxy: [String: UInt64] = [:]
        var attributedDownSumByProxy: [String: UInt64] = [:]
        var selfDirectUpByProxy: [String: UInt64] = [:]
        var selfDirectDownByProxy: [String: UInt64] = [:]

        for attr in proxyAttrs {
            attributedUpSumByProxy[attr.proxyProcess, default: 0] &+= attr.estWanUp
            attributedDownSumByProxy[attr.proxyProcess, default: 0] &+= attr.estWanDown
            if attr.appProcess == "__proxy_direct__" {
                selfDirectUpByProxy[attr.proxyProcess, default: 0] &+= attr.estWanUp
                selfDirectDownByProxy[attr.proxyProcess, default: 0] &+= attr.estWanDown
                continue
            }
            guard attr.estWanUp > 0 || attr.estWanDown > 0 else { continue }

            if var existing = sharedAppsMap[attr.displayName] {
                existing.wanUp &+= attr.estWanUp
                existing.wanDown &+= attr.estWanDown
                existing.idleWanUp &+= attr.estIdleWanUp
                existing.isProxiedEstimate = true
                if existing.bundleId.isEmpty && !attr.bundleId.isEmpty { existing.bundleId = attr.bundleId }
                if existing.path.isEmpty && !attr.path.isEmpty { existing.path = attr.path }
                sharedAppsMap[attr.displayName] = existing
            } else {
                let cat = AppCategoryCatalog.classify(process: attr.appProcess, displayName: attr.displayName, bundleId: attr.bundleId, overrides: settings.appCategoryOverrides)
                sharedAppsMap[attr.displayName] = AppUsageRow(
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
                    isProxiedEstimate: true
                )
            }
        }

        var uploadList = sharedAppsMap.values.filter { $0.wanUp > 0 }
        var downloadList = sharedAppsMap.values.filter { $0.wanDown > 0 }

        for proxyRow in proxyCores {
            let proc = proxyRow.process
            if proxyRow.wanUp > 0 {
                let selfDirectUp = selfDirectUpByProxy[proc] ?? 0
                let totalAttrUp = attributedUpSumByProxy[proc] ?? 0
                let realClientAttrUp = totalAttrUp > selfDirectUp ? (totalAttrUp - selfDirectUp) : 0
                let residualUp = proxyRow.wanUp > realClientAttrUp ? (proxyRow.wanUp - realClientAttrUp) : 0
                if residualUp > 0 {
                    var r = proxyRow
                    r.wanUp = residualUp
                    if realClientAttrUp > 0 {
                        r.displayName = "\(proxyRow.displayName)（代理自身）"
                    }
                    uploadList.append(r)
                }
            }
            if proxyRow.wanDown > 0 {
                let selfDirectDown = selfDirectDownByProxy[proc] ?? 0
                let totalAttrDown = attributedDownSumByProxy[proc] ?? 0
                let realClientAttrDown = totalAttrDown > selfDirectDown ? (totalAttrDown - selfDirectDown) : 0
                let residualDown = proxyRow.wanDown > realClientAttrDown ? (proxyRow.wanDown - realClientAttrDown) : 0
                if residualDown > 0 {
                    var r = proxyRow
                    r.wanDown = residualDown
                    if realClientAttrDown > 0 {
                        r.displayName = "\(proxyRow.displayName)（代理自身）"
                    }
                    downloadList.append(r)
                }
            }
        }

        uploadList.sort { $0.wanUp > $1.wanUp }
        downloadList.sort { $0.wanDown > $1.wanDown }
        return (uploadList, downloadList)
    }

    private func buildLiveTopProcesses(from snap: CollectorLiveSnapshot) -> [LiveProcessRateItem] {
        var byDisplay: [String: LiveProcessRateItem] = [:]

        // 1. 聚合非代理核心的直接物理连接实时速率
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

        // 2. 合入经本地代理转发的客户端实时速率（避免只显示 Clash/mihomo 外壳）
        var proxiedUpSum: Double = 0
        var proxiedDownSum: Double = 0
        for pItem in snap.liveProxiedClientRates where pItem.upRate > 0.5 || pItem.downRate > 0.5 {
            proxiedUpSum += pItem.upRate
            proxiedDownSum += pItem.downRate
            if var cur = byDisplay[pItem.displayName] {
                cur.upRate += pItem.upRate
                cur.downRate += pItem.downRate
                cur.isProxied = true
                byDisplay[pItem.displayName] = cur
            } else {
                byDisplay[pItem.displayName] = pItem
            }
        }

        // 3. 若代理核心自身有未被客户端覆盖的剩余实时速率，作为残差补充
        var proxyCoreUp: Double = 0
        var proxyCoreDown: Double = 0
        var sampleProxyConn: ActiveConnection? = nil
        for conn in snap.activeConnections where ProxyDetector.isProxyCore(conn.process) {
            proxyCoreUp += conn.upRate
            proxyCoreDown += conn.downRate
            if sampleProxyConn == nil { sampleProxyConn = conn }
        }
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

    private static func sumCumulative64(_ map: [String: IfStat]) -> (up: UInt64, down: UInt64) {
        var u: UInt64 = 0
        var d: UInt64 = 0
        for (iface, st) in map where Counters.isCounted(iface) {
            u &+= st.obytes
            d &+= st.ibytes
        }
        return (u, d)
    }

    private func updateSessionAndHotspotState(from snap: CollectorLiveSnapshot) {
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

        let cum = Self.sumCumulative64(snap.cumulative64)
        if loc.locationId != "loc_offline" && loc.locationId != sessionLocationId {
            sessionLocationId = loc.locationId
            sessionStartedAt = snap.timestamp
            sessionBaselineUp = cum.up
            sessionBaselineDown = cum.down
            pendingSessionUpBytes = 0
            pendingSessionDownBytes = 0
            networkControl.handleActiveNetworkContext(ssid: loc.ssid, isHotspot: hotspotDetected)
        } else if let bUp = sessionBaselineUp, let bDown = sessionBaselineDown {
            pendingSessionUpBytes = cum.up >= bUp ? (cum.up - bUp) : 0
            pendingSessionDownBytes = cum.down >= bDown ? (cum.down - bDown) : 0
        } else {
            sessionBaselineUp = cum.up
            sessionBaselineDown = cum.down
        }

        if hotspotDetected {
            let candidates = buildLiveTopProcesses(from: snap).filter { item in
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
            let cum = Self.sumCumulative64(snap.cumulative64)
            sessionBaselineUp = cum.up
            sessionBaselineDown = cum.down
        }
        sessionStartedAt = Date()
        pendingSessionUpBytes = 0
        pendingSessionDownBytes = 0
        sessionUpBytes = 0
        sessionDownBytes = 0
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
            return ListeningPortsScanner.terminateProcess(pid: pid, force: false)
        }
        return false
    }
}
