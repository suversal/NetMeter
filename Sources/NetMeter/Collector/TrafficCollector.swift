import Foundation
import Network

struct LiveProcessRateItem: Identifiable, Equatable, Sendable {
    var id: String { displayName }
    let process: String
    let displayName: String
    let bundleId: String
    let path: String
    var upRate: Double
    var downRate: Double
    var isProxied: Bool

    var totalRate: Double { upRate + downRate }
}

struct CollectorLiveSnapshot: Sendable {
    let timestamp: Date
    let activeLocation: NetworkLocationRecord
    let isUserIdle: Bool
    let totalUpRate: Double
    let totalDownRate: Double
    let wanUpRate: Double
    let wanDownRate: Double
    let lanUpRate: Double
    let lanDownRate: Double
    let rateHistory: [RatePoint]
    let pendingTodayByLoc: [String: TrafficBucket]
    let pendingTodayProcsByLoc: [String: [String: Database.ProcessDeltaRecord]]
    let pendingTodayProxyAttrsByLoc: [String: [String: Database.ProxyAttributionRecord]]
    let ongoingEvent: UploadEventRecord?
    let activeConnections: [ActiveConnection]
    let liveProxiedClientRates: [LiveProcessRateItem]
    var sampledProcessRates: LiveProcessRates? = nil
    let discoveredProxyPorts: [Int]
    let nettopAvailable: Bool
    var lastConnectionSampleAt: Date? = nil
    let networkSummary: NetworkSummary
    let cumulative64: [String: IfStat]
    let bootTime: Int
    let sinceDate: Date
    // 采集器本次运行确认的增量，不受网卡累计值补齐高位或重新连接的影响。
    var sampledTraffic: IfStat? = nil

    var processRates: LiveProcessRates {
        if let sampledProcessRates { return sampledProcessRates }
        guard !activeConnections.isEmpty || !liveProxiedClientRates.isEmpty else { return .empty }
        return LiveProcessRates(
            connections: activeConnections, proxied: liveProxiedClientRates,
            wanUp: wanUpRate, wanDown: wanDownRate
        )
    }
}

/// 后台采集协调器（v3：集成位置识别 A7、无人值守检测 A3、去向聚合 A4、上传突发事件检测 A2 与代理流量归因）
final class TrafficCollector: @unchecked Sendable {
    private struct WindowBudgetSlice: Sendable {
        let minKey: Database.MinuteLocKey
        let hrKey: Database.HourLocKey
        var up: UInt64
        var down: UInt64
    }

    private let db: Database
    private let queue = DispatchQueue(label: "com.local.netmeter.collector", qos: .utility)
    private let flowQueue = DispatchQueue(label: "com.local.netmeter.flow", qos: .utility)
    private let envQueue = DispatchQueue(label: "com.local.netmeter.collector.env", qos: .utility)
    #if NETMETER_TESTS
    private let interfaceSampler = InterfaceSampler(
        sysctlProvider: { [:] }, netstatProvider: { [:] }, bootTimeProvider: { 1000 }
    )
    #else
    private let interfaceSampler = InterfaceSampler()
    #endif
    private let flowSampler = FlowSampler()
    private let eventDetector = UploadEventDetector()

    private var interfaceTimer: DispatchSourceTimer?
    private var flushTimer: DispatchSourceTimer?
    private var pathMonitor: NWPathMonitor?
    private var envRefreshWorkItem: DispatchWorkItem?
    private var isShuttingDown = false
    private var lastActiveTrafficAt: Date = Date()

    private var settings: AppSettingsData
    private var customRules: [CIDRRule] = []
    private var sinceDate: Date = Date()
    private var startupDate = Date()
    private var startupLocationID = "loc_unattributed_gap"

    private var currentLocation = NetworkLocationRecord(
        locationId: "loc_home_default",
        name: "家庭网络",
        ssid: "",
        gatewayMAC: "",
        interfaceName: "en0",
        includeInISP: true,
        createdTs: Int(Date().timeIntervalSince1970),
        lastSeenTs: Int(Date().timeIntervalSince1970)
    )

    private var windowIfUpBudget: UInt64 = 0
    private var windowIfDownBudget: UInt64 = 0
    private var sampledTraffic = IfStat(ibytes: 0, obytes: 0)
    private var windowSliceShares: [WindowBudgetSlice] = []
    private var recentProxyClientSlices: [(ts: Date, clients: [String: ProxyClientSampleDelta])] = []

    private var latestWanUpRate: Double = 0
    private var latestWanDownRate: Double = 0
    private var latestLanUpRate: Double = 0
    private var latestLanDownRate: Double = 0
    private var latestOngoingEvent: UploadEventRecord? = nil
    private var lastFlowSampleAt: Date = .distantPast
    private var isFlowSampling = false
    private var wasSkippingBackgroundFlow = false

    private var rateRing: [RatePoint] = []
    private let maxRingPoints = 720

    private var pendingMinutes: [Database.MinuteLocKey: TrafficBucket] = [:]
    private var pendingHours: [Database.HourLocKey: TrafficBucket] = [:]
    private var pendingProcHours: [Database.HourLocKey: [String: Database.ProcessDeltaRecord]] = [:]
    private var pendingProxyAttrHours: [Database.HourLocKey: [String: Database.ProxyAttributionRecord]] = [:]
    private var pendingDestHours: [Database.HourLocKey: [String: Database.DestinationDeltaRecord]] = [:]
    private var pendingTodayHoursDirty = true
    private var pendingTodayProcsDirty = true
    private var pendingTodayAttrsDirty = true
    private var cachedPendingDayStart: Int = -1
    private var cachedPendingTodayByLoc: [String: TrafficBucket] = [:]
    private var cachedPendingProcsByLoc: [String: [String: Database.ProcessDeltaRecord]] = [:]
    private var cachedPendingAttrsByLoc: [String: [String: Database.ProxyAttributionRecord]] = [:]

    private var cachedConnections: [ActiveConnection] = []
    private var lastConnectionSampleAt: Date?
    private var cachedLiveProxyRates: [LiveProcessRateItem] = []
    private var cachedProcessRates: LiveProcessRates?
    private var cachedDiscoveredProxyPorts: [Int] = ProxyDetector.defaultProxyPorts.compactMap(Int.init).sorted()
    private var cachedNettopAvailable: Bool = true
    private var cachedNetwork: NetworkSummary = .placeholder
    private var lastNetworkCheckAt: Date = .distantPast
    private var lastPruneAt: Date = Date()
    private var resetGeneration: UInt64 = 0
    private var isUIVisible: Bool = false

    var onSnapshot: (@Sendable (CollectorLiveSnapshot, Bool) -> Void)?

    init(db: Database, initialSettings: AppSettingsData) {
        self.db = db
        self.settings = initialSettings
        self.customRules = initialSettings.parsedCustomRules
    }

    func start() {
        queue.async { [weak self] in
            guard let self else { return }
            let baseline = self.db.loadBaseline()
            self.sinceDate = baseline.since

            let detLoc = LocationDetector.detectCurrent()
            self.currentLocation = self.db.registerOrTouchLocation(detLoc)
            self.cachedNetwork = NetworkInfoReader.current()
            self.lastNetworkCheckAt = Date()

            let gap = self.interfaceSampler.initializeBaseline(
                savedBootTime: baseline.bootTime,
                savedIfLast: baseline.ifLast
            )
            let rulesSnap = self.customRules
            self.isFlowSampling = true
            self.lastFlowSampleAt = Date()
            self.flowQueue.async { [weak self] in
                guard let self else { return }
                self.flowSampler.establishInitialBaseline(customRules: rulesSnap)
                self.queue.async { [weak self] in
                    self?.isFlowSampling = false
                    self?.lastFlowSampleAt = Date()
                }
            }

            self.startupDate = Date()
            self.startupLocationID = baseline.lastLocationId == self.currentLocation.locationId
                ? self.currentLocation.locationId : "loc_unattributed_gap"
            self.recordStartupGapLocked(up: gap.gapUp, down: gap.gapDown)
            _ = self.flushLocked()

            let now = Date()
            let curMinTs = TimeBucket.startOfMinute(now)
            let tenMinStart = curMinTs - 600
            let recentMinutes = self.db.queryMinuteSeriesRaw(from: tenMinStart, to: curMinTs, locationFilter: .allLocations)
            if !recentMinutes.isEmpty {
                for mTs in stride(from: tenMinStart, to: curMinTs, by: 60) {
                    guard let b = recentMinutes[mTs] else { continue }
                    let totalUp = Double(max(b.totalUp, b.wanUp &+ b.lanUp)) / 60.0
                    let totalDown = Double(max(b.totalDown, b.wanDown &+ b.lanDown)) / 60.0
                    let wanUp = Double(b.wanUp) / 60.0
                    let wanDown = Double(b.wanDown) / 60.0
                    let lanUp = Double(b.lanUp) / 60.0
                    let lanDown = Double(b.lanDown) / 60.0
                    for offset in stride(from: 2, to: 60, by: 5) {
                        let ts = mTs + offset
                        let d = Date(timeIntervalSince1970: TimeInterval(ts))
                        self.rateRing.append(RatePoint(
                            timestampMs: ts * 1000,
                            date: d,
                            totalUpRate: totalUp,
                            totalDownRate: totalDown,
                            wanUpRate: wanUp,
                            wanDownRate: wanDown,
                            lanUpRate: lanUp,
                            lanDownRate: lanDown
                        ))
                    }
                }
            }
            if self.rateRing.isEmpty {
                for i in stride(from: 30, through: 1, by: -1) {
                    let d = now.addingTimeInterval(TimeInterval(-i * 2))
                    self.rateRing.append(RatePoint(
                        timestampMs: Int(d.timeIntervalSince1970 * 1000),
                        date: d,
                        totalUpRate: 0,
                        totalDownRate: 0,
                        wanUpRate: 0,
                        wanDownRate: 0,
                        lanUpRate: 0,
                        lanDownRate: 0
                    ))
                }
            }

            self.scheduleTimersLocked()
            self.setupPathMonitorLocked()
            self.emitSnapshotLocked(totalUpRate: 0, totalDownRate: 0, isIdle: false, didFlush: true)
        }
    }

    private func setupPathMonitorLocked() {
        pathMonitor?.cancel()
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] _ in
            self?.scheduleEnvironmentRefreshOnEnvQueue(delay: 0.25)
        }
        monitor.start(queue: envQueue)
        pathMonitor = monitor
    }

    private func triggerEnvironmentRefreshAsync(delay: TimeInterval = 0) {
        envQueue.async { [weak self] in
            self?.scheduleEnvironmentRefreshOnEnvQueue(delay: delay)
        }
    }

    private func scheduleEnvironmentRefreshOnEnvQueue(delay: TimeInterval) {
        envRefreshWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let net = NetworkInfoReader.current()
            let det = LocationDetector.detectCurrent()
            let registeredLoc: NetworkLocationRecord? = (det.locationId != "loc_offline")
                ? self.db.registerOrTouchLocation(det)
                : nil
            self.queue.async { [weak self] in
                guard let self, !self.isShuttingDown else { return }
                self.cachedNetwork = net
                if let registeredLoc {
                    self.currentLocation = registeredLoc
                }
                self.lastNetworkCheckAt = Date()
            }
        }
        envRefreshWorkItem = work
        if delay <= 0 {
            envQueue.async(execute: work)
        } else {
            envQueue.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    func setUIVisible(_ visible: Bool) {
        queue.async { [weak self] in
            guard let self, self.isUIVisible != visible else { return }
            self.isUIVisible = visible
            if !visible && self.settings.flowRefreshMode == .ultraLowPower && !self.isShuttingDown {
                self.flowQueue.async { [weak self] in
                    self?.flowSampler.suspendStreaming()
                }
            }
            if visible && !self.isShuttingDown {
                let idle = IdleDetector.shared.isUserIdle(thresholdSeconds: self.settings.idleThresholdSeconds)
                self.emitSnapshotLocked(
                    totalUpRate: self.rateRing.last?.totalUpRate ?? 0,
                    totalDownRate: self.rateRing.last?.totalDownRate ?? 0,
                    isIdle: idle,
                    didFlush: false
                )
            }
        }
    }

    func updateSettings(_ newSettings: AppSettingsData) {
        queue.async { [weak self] in
            guard let self, !self.isShuttingDown else { return }
            let intervalChanged = self.settings.interfaceSampleSeconds != newSettings.interfaceSampleSeconds
            let becameUltraLow = newSettings.flowRefreshMode == .ultraLowPower && !self.isUIVisible
            self.settings = newSettings
            self.customRules = newSettings.parsedCustomRules
            if intervalChanged {
                self.scheduleTimersLocked()
            }
            if becameUltraLow {
                self.flowQueue.async { [weak self] in
                    self?.flowSampler.suspendStreaming()
                }
            }
        }
    }

    /// 将查询回调排在已经开始的写库及其快照之后。读库本身仍在独立的读队列执行。
    func afterPendingWrites(_ completion: @escaping @MainActor @Sendable () -> Void) {
        queue.async { DispatchQueue.main.async { completion() } }
    }

    func flushPendingAsync(finalizeEvents: Bool = false, completion: (@MainActor @Sendable () -> Void)? = nil) {
        queue.async { [weak self] in
            guard let self else {
                if let completion { DispatchQueue.main.async { completion() } }
                return
            }
            if !self.isShuttingDown {
                let ifRes = self.interfaceSampler.sample()
                self.recordInterfaceDeltaLocked(ifRes)
                if finalizeEvents {
                    self.eventDetector.finalizeIfNeeded(db: self.db)
                    self.latestOngoingEvent = nil
                }
                let committed = self.flushLocked()
                // 快照和 completion 顺序投递到主队列，刷新不会再读取已提交的待写批次。
                self.emitSnapshotLocked(
                    totalUpRate: self.rateRing.last?.totalUpRate ?? 0,
                    totalDownRate: self.rateRing.last?.totalDownRate ?? 0,
                    isIdle: IdleDetector.shared.isUserIdle(thresholdSeconds: self.settings.idleThresholdSeconds),
                    didFlush: committed
                )
            }
            if let completion {
                DispatchQueue.main.async { completion() }
            }
        }
    }

    func handleSystemDidWake() {
        queue.async { [weak self] in
            guard let self, !self.isShuttingDown else { return }
            let wakeRes = self.interfaceSampler.reconcileAfterWake()
            self.recordInterfaceDeltaLocked(wakeRes)
            let committed = self.flushLocked()
            let idle = IdleDetector.shared.isUserIdle(thresholdSeconds: self.settings.idleThresholdSeconds)
            self.emitSnapshotLocked(totalUpRate: 0, totalDownRate: 0, isIdle: idle, didFlush: committed)
            self.triggerEnvironmentRefreshAsync(delay: 0.05)
        }
    }

    func shutdownAndFlush(completion: (@MainActor @Sendable () -> Void)? = nil) {
        queue.async { [weak self] in
            guard let self else {
                if let completion { DispatchQueue.main.async { completion() } }
                return
            }
            self.performShutdownAndFlushLocked()
            if let completion {
                DispatchQueue.main.async { completion() }
            }
        }
    }

    func flushForSignalExitOnBackground() {
        queue.sync {
            self.performShutdownAndFlushLocked()
        }
    }

    private func performShutdownAndFlushLocked() {
        guard !isShuttingDown else { return }
        isShuttingDown = true
        interfaceTimer?.cancel()
        interfaceTimer = nil
        flushTimer?.cancel()
        flushTimer = nil
        pathMonitor?.cancel()
        pathMonitor = nil
        envQueue.async { [weak self] in
            self?.envRefreshWorkItem?.cancel()
            self?.envRefreshWorkItem = nil
        }
        flowSampler.suspendStreaming()

        let ifRes = interfaceSampler.sample()
        recordInterfaceDeltaLocked(ifRes)
        eventDetector.finalizeIfNeeded(db: db)
        latestOngoingEvent = nil
        _ = flushLocked()
    }

    func resetAllDataAsync(completion: (@MainActor @Sendable (Bool) -> Void)? = nil) {
        queue.async { [weak self] in
            guard let self else {
                if let completion { DispatchQueue.main.async { completion(false) } }
                return
            }
            let ok = self.db.resetAllTrafficData(
                currentBootTime: self.interfaceSampler.bootTime,
                currentIfLast: self.interfaceSampler.verifiedBaselines
            )
            if ok {
                self.interfaceSampler.discardUnverifiedHistory()
                self.resetGeneration &+= 1
                self.pendingMinutes.removeAll()
                self.pendingHours.removeAll()
                self.pendingProcHours.removeAll()
                self.pendingProxyAttrHours.removeAll()
                self.pendingTodayHoursDirty = true
                self.pendingTodayProcsDirty = true
                self.pendingTodayAttrsDirty = true
                self.pendingDestHours.removeAll()
                self.recentProxyClientSlices.removeAll()
                self.clearLiveFlowLocked()
                self.lastConnectionSampleAt = nil
                self.eventDetector.reset()
                self.latestOngoingEvent = nil
                self.windowIfUpBudget = 0
                self.windowIfDownBudget = 0
                self.windowSliceShares.removeAll()

                let now = Date()
                self.sinceDate = now
                self.rateRing.removeAll(keepingCapacity: true)
                for i in stride(from: 30, through: 1, by: -1) {
                    let d = now.addingTimeInterval(TimeInterval(-i * 2))
                    self.rateRing.append(RatePoint(
                        timestampMs: Int(d.timeIntervalSince1970 * 1000),
                        date: d,
                        totalUpRate: 0,
                        totalDownRate: 0,
                        wanUpRate: 0,
                        wanDownRate: 0,
                        lanUpRate: 0,
                        lanDownRate: 0
                    ))
                }
                self.flowSampler.suspendStreaming()
                self.flowQueue.async { [weak self] in
                    self?.flowSampler.resetBaseline()
                }
                self.emitSnapshotLocked(totalUpRate: 0, totalDownRate: 0, isIdle: false, didFlush: true)
            }
            if let completion {
                DispatchQueue.main.async { completion(ok) }
            }
        }
    }

    // MARK: - Timers & Tick

    private func scheduleTimersLocked() {
        interfaceTimer?.cancel()
        flushTimer?.cancel()

        let sec = max(1, min(2, settings.interfaceSampleSeconds))
        let t1 = DispatchSource.makeTimerSource(queue: queue)
        t1.schedule(deadline: .now() + .seconds(sec), repeating: .seconds(sec), leeway: .milliseconds(250))
        t1.setEventHandler { [weak self] in
            autoreleasepool {
                self?.tickLocked()
            }
        }
        t1.resume()
        interfaceTimer = t1

        let t2 = DispatchSource.makeTimerSource(queue: queue)
        t2.schedule(deadline: .now() + .seconds(30), repeating: .seconds(30), leeway: .seconds(1))
        t2.setEventHandler { [weak self] in
            autoreleasepool {
                guard let self else { return }
                let didCommit = self.flushLocked()
                if Date().timeIntervalSince(self.lastPruneAt) > 3600 {
                    self.lastPruneAt = Date()
                    self.db.pruneOldRecords()
                }
                let idle = IdleDetector.shared.isUserIdle(thresholdSeconds: self.settings.idleThresholdSeconds)
                self.emitSnapshotLocked(
                    totalUpRate: self.rateRing.last?.totalUpRate ?? 0,
                    totalDownRate: self.rateRing.last?.totalDownRate ?? 0,
                    isIdle: idle,
                    didFlush: didCommit
                )
            }
        }
        t2.resume()
        flushTimer = t2
    }

    private func clearLiveFlowLocked() {
        cachedConnections.removeAll()
        cachedLiveProxyRates.removeAll()
        cachedProcessRates = nil
        latestWanUpRate = 0
        latestWanDownRate = 0
        latestLanUpRate = 0
        latestLanDownRate = 0
    }

    private func tickLocked() {
        guard !isShuttingDown else { return }
        let ifRes = interfaceSampler.sample()
        let skipBackgroundFlow = (settings.flowRefreshMode == .ultraLowPower && !isUIVisible)
        if skipBackgroundFlow {
            if !wasSkippingBackgroundFlow {
                wasSkippingBackgroundFlow = true
                windowIfUpBudget = 0
                windowIfDownBudget = 0
                windowSliceShares.removeAll(keepingCapacity: true)
                clearLiveFlowLocked()
            }
        } else if wasSkippingBackgroundFlow {
            wasSkippingBackgroundFlow = false
            windowIfUpBudget = 0
            windowIfDownBudget = 0
            windowSliceShares.removeAll(keepingCapacity: true)
            flowQueue.async { [weak self] in
                self?.flowSampler.resetBaseline()
            }
        }
        recordInterfaceDeltaLocked(ifRes, accumulateFlowBudget: !skipBackgroundFlow)

        let isIdle = IdleDetector.shared.isUserIdle(thresholdSeconds: settings.idleThresholdSeconds)
        let elapsedFlow = ifRes.now.timeIntervalSince(lastFlowSampleAt)
        let targetFlowInterval: TimeInterval
        switch settings.flowRefreshMode {
        case .adaptive:
            let activeBytes = ifRes.liveUp &+ ifRes.liveDown
            if isUIVisible {
                targetFlowInterval = activeBytes >= 2_048 ? 2.0 : 5.0
            } else {
                targetFlowInterval = activeBytes >= 4_096 ? 10.0 : 20.0
            }
        case .fast3s, .standard5s, .eco10s:
            targetFlowInterval = isUIVisible ? settings.flowRefreshMode.baseInterval : max(10.0, settings.flowRefreshMode.baseInterval)
        case .ultraLowPower:
            targetFlowInterval = 2.0
        }

        let hasMeaningfulTraffic = (windowIfUpBudget &+ windowIfDownBudget) >= 512
        // 最后一条连接关闭时可能没有新字节，仍需消费流中已经到达的空帧。
        let needFlow = hasMeaningfulTraffic || !cachedConnections.isEmpty || !cachedLiveProxyRates.isEmpty
        if !skipBackgroundFlow && !isFlowSampling && needFlow && elapsedFlow >= (targetFlowInterval - 0.15) && flowSampler.prepareOrHasReadySample() {
            isFlowSampling = true
            let snapBudgetUp = windowIfUpBudget
            let snapBudgetDown = windowIfDownBudget
            let snapSlices = windowSliceShares
            windowIfUpBudget = 0
            windowIfDownBudget = 0
            windowSliceShares.removeAll(keepingCapacity: true)
            let rulesSnap = customRules
            let curTotalUpRate = ifRes.totalUpRate
            let curTotalDownRate = ifRes.totalDownRate
            let sampleGen = resetGeneration
            let sampleLocationId = currentLocation.locationId

            // 在独立 flowQueue 异步执行 nettop 采样，使物理网卡 1~2s 定时器保持严格匀速、零队列阻塞
            flowQueue.async { [weak self] in
                guard let self else { return }
                let rawFlow = self.flowSampler.sample(
                    customRules: rulesSnap,
                    maxNewConnUpBudget: snapBudgetUp,
                    maxNewConnDownBudget: snapBudgetDown
                )
                self.queue.async { [weak self] in
                    guard let self else { return }
                    // 若在途采样期间触发了清空统计或停机，立即丢弃旧代际样本，杜绝旧数据复活
                    guard !self.isShuttingDown && self.resetGeneration == sampleGen else {
                        self.isFlowSampling = false
                        return
                    }
                    var flowRes = rawFlow
                    if flowRes.waitingForFrame {
                        // 没有消费新帧，物理窗口也应留给下一次采样。
                        self.windowIfUpBudget &+= snapBudgetUp
                        self.windowIfDownBudget &+= snapBudgetDown
                        var restoredSlices = snapSlices
                        for slice in self.windowSliceShares { self.appendOrMergeSlice(slice, into: &restoredSlices) }
                        self.windowSliceShares = restoredSlices
                        self.isFlowSampling = false
                        return
                    }
                    if !flowRes.discoveredProxyPorts.isEmpty {
                        self.cachedDiscoveredProxyPorts = flowRes.discoveredProxyPorts
                    }

                    // 严格从新窗口预算扣除被在途 nettop 借用的增量并同步迁移分片份额，彻底杜绝物理字节二次重复抵扣
                    var effectiveSlices = snapSlices
                    let sumUp = flowRes.wanUpDelta &+ flowRes.lanUpDelta
                    let sumDown = flowRes.wanDownDelta &+ flowRes.lanDownDelta
                    let borrowedUp = sumUp > snapBudgetUp
                        ? self.consumeFromLiveWindowUpLocked(needed: sumUp - snapBudgetUp, into: &effectiveSlices)
                        : 0
                    let borrowedDown = sumDown > snapBudgetDown
                        ? self.consumeFromLiveWindowDownLocked(needed: sumDown - snapBudgetDown, into: &effectiveSlices)
                        : 0
                    let totalBudgetUp = snapBudgetUp &+ borrowedUp
                    let totalBudgetDown = snapBudgetDown &+ borrowedDown

                    self.clampFlowToInterfaceBudget(&flowRes, budgetUp: totalBudgetUp, budgetDown: totalBudgetDown)
                    self.lastFlowSampleAt = flowRes.now
                    let safeDt = max(0.25, flowRes.dt)
                    let idleNow = IdleDetector.shared.isUserIdle(thresholdSeconds: self.settings.idleThresholdSeconds)
                    let (eventApps, eventDests) = self.recordFlowDeltaLocked(
                        flowRes,
                        slices: effectiveSlices,
                        fallbackLocationId: sampleLocationId,
                        isIdle: idleNow
                    )

                    let effectiveWanRate = curTotalUpRate > 0 ? min(self.latestWanUpRate, curTotalUpRate) : self.latestWanUpRate
                    let prevOngoing = self.latestOngoingEvent
                    self.latestOngoingEvent = self.eventDetector.processSample(
                        now: flowRes.now,
                        locationId: sampleLocationId,
                        wanUpRateBps: effectiveWanRate,
                        wanUpDeltaBytes: flowRes.wanUpDelta,
                        isIdle: idleNow,
                        thresholdMbps: self.settings.eventThresholdMbps,
                        minDurationSeconds: self.settings.eventMinDurationSeconds,
                        appSlices: eventApps,
                        destSlices: eventDests,
                        db: self.db,
                        sampleDt: safeDt
                    )
                    self.isFlowSampling = false
                    if (prevOngoing == nil && self.latestOngoingEvent != nil) || (prevOngoing != nil && self.latestOngoingEvent == nil) {
                        let didCommit = self.flushLocked()
                        self.emitSnapshotLocked(totalUpRate: curTotalUpRate, totalDownRate: curTotalDownRate, isIdle: idleNow, didFlush: didCommit)
                    }
                }
            }
        }

        let activeBytesNow = ifRes.liveUp &+ ifRes.liveDown
        if activeBytesNow >= 2_048 {
            lastActiveTrafficAt = ifRes.now
        } else if ifRes.now.timeIntervalSince(lastActiveTrafficAt) >= 30.0 {
            // 连续 30 秒无有效流量时自动休眠常驻 nettop 流进程，保持纯空载 0% 额外 CPU
            clearLiveFlowLocked()
            flowQueue.async { [flowSampler] in
                flowSampler.suspendStreaming()
            }
            lastActiveTrafficAt = ifRes.now
        }

        // 已由 NWPathMonitor 驱动切网事件，低频 180s 兜底刷新统一投递至独立 envQueue，绝不阻塞采集定时器队列
        if ifRes.now.timeIntervalSince(lastNetworkCheckAt) >= 180.0 {
            lastNetworkCheckAt = ifRes.now
            triggerEnvironmentRefreshAsync(delay: 0)
        }

        let effectiveWanUp = min(latestWanUpRate, ifRes.totalUpRate)
        let effectiveWanDown = min(latestWanDownRate, ifRes.totalDownRate)
        let effectiveLanUp = min(latestLanUpRate, max(0, ifRes.totalUpRate - effectiveWanUp))
        let effectiveLanDown = min(latestLanDownRate, max(0, ifRes.totalDownRate - effectiveWanDown))

        let point = RatePoint(
            timestampMs: Int(ifRes.now.timeIntervalSince1970 * 1000),
            date: ifRes.now,
            totalUpRate: ifRes.totalUpRate,
            totalDownRate: ifRes.totalDownRate,
            wanUpRate: ifRes.totalUpRate < 1 ? 0 : effectiveWanUp,
            wanDownRate: ifRes.totalDownRate < 1 ? 0 : effectiveWanDown,
            lanUpRate: ifRes.totalUpRate < 1 ? 0 : effectiveLanUp,
            lanDownRate: ifRes.totalDownRate < 1 ? 0 : effectiveLanDown
        )
        rateRing.append(point)
        if rateRing.count > maxRingPoints {
            rateRing.removeFirst(rateRing.count - maxRingPoints)
        }

        emitSnapshotLocked(totalUpRate: ifRes.totalUpRate, totalDownRate: ifRes.totalDownRate, isIdle: isIdle, didFlush: false)
    }

    private func appendOrMergeSlice(_ item: WindowBudgetSlice, into list: inout [WindowBudgetSlice]) {
        guard item.up > 0 || item.down > 0 else { return }
        if let idx = list.firstIndex(where: { $0.minKey == item.minKey && $0.hrKey == item.hrKey }) {
            list[idx].up &+= item.up
            list[idx].down &+= item.down
        } else {
            list.append(item)
        }
    }

    private func consumeFromLiveWindowUpLocked(needed: UInt64, into effectiveSlices: inout [WindowBudgetSlice]) -> UInt64 {
        guard needed > 0 && windowIfUpBudget > 0 else { return 0 }
        let target = min(needed, windowIfUpBudget)
        let total = windowIfUpBudget
        var deducted: [UInt64] = windowSliceShares.map { s in
            min(s.up, UInt64((Double(target) * Double(s.up)) / Double(total)))
        }
        var rem = target - deducted.reduce(0, &+)
        for i in windowSliceShares.indices where rem > 0 && windowSliceShares[i].up > deducted[i] {
            let add = min(rem, windowSliceShares[i].up - deducted[i])
            deducted[i] &+= add
            rem -= add
        }
        var consumedSum: UInt64 = 0
        for i in windowSliceShares.indices where deducted[i] > 0 {
            let take = deducted[i]
            windowSliceShares[i].up -= take
            consumedSum &+= take
            appendOrMergeSlice(
                WindowBudgetSlice(minKey: windowSliceShares[i].minKey, hrKey: windowSliceShares[i].hrKey, up: take, down: 0),
                into: &effectiveSlices
            )
        }
        windowIfUpBudget = windowIfUpBudget >= consumedSum ? (windowIfUpBudget - consumedSum) : 0
        windowSliceShares.removeAll { $0.up == 0 && $0.down == 0 }
        return consumedSum
    }

    private func consumeFromLiveWindowDownLocked(needed: UInt64, into effectiveSlices: inout [WindowBudgetSlice]) -> UInt64 {
        guard needed > 0 && windowIfDownBudget > 0 else { return 0 }
        let target = min(needed, windowIfDownBudget)
        let total = windowIfDownBudget
        var deducted: [UInt64] = windowSliceShares.map { s in
            min(s.down, UInt64((Double(target) * Double(s.down)) / Double(total)))
        }
        var rem = target - deducted.reduce(0, &+)
        for i in windowSliceShares.indices where rem > 0 && windowSliceShares[i].down > deducted[i] {
            let add = min(rem, windowSliceShares[i].down - deducted[i])
            deducted[i] &+= add
            rem -= add
        }
        var consumedSum: UInt64 = 0
        for i in windowSliceShares.indices where deducted[i] > 0 {
            let take = deducted[i]
            windowSliceShares[i].down -= take
            consumedSum &+= take
            appendOrMergeSlice(
                WindowBudgetSlice(minKey: windowSliceShares[i].minKey, hrKey: windowSliceShares[i].hrKey, up: 0, down: take),
                into: &effectiveSlices
            )
        }
        windowIfDownBudget = windowIfDownBudget >= consumedSum ? (windowIfDownBudget - consumedSum) : 0
        windowSliceShares.removeAll { $0.up == 0 && $0.down == 0 }
        return consumedSum
    }

    /// 将已钳制的 (wan, lan) 按各分片物理容量等比切分，严格保证每个分片内 wan_i + lan_i <= capacity_i 且总和精确守恒
    private static func apportionClassified(
        wan: UInt64,
        lan: UInt64,
        capacities: [UInt64]
    ) -> [(wan: UInt64, lan: UInt64)] {
        let n = capacities.count
        guard n > 0 else { return [] }
        let capSum = capacities.reduce(0, &+)
        let clampedWan = min(wan, capSum)
        let clampedLan = min(lan, capSum - clampedWan)
        let totalClassified = clampedWan &+ clampedLan
        guard totalClassified > 0 && capSum > 0 else {
            return Array(repeating: (0, 0), count: n)
        }

        var c = capacities.map { min($0, UInt64((Double(totalClassified) * Double($0)) / Double(capSum))) }
        var remC = totalClassified - c.reduce(0, &+)
        for i in 0..<n where remC > 0 && capacities[i] > c[i] {
            let add = min(remC, capacities[i] - c[i])
            c[i] &+= add
            remC -= add
        }

        var w = c.map { min($0, UInt64((Double($0) * Double(clampedWan)) / Double(totalClassified))) }
        var remW = clampedWan - w.reduce(0, &+)
        for i in 0..<n where remW > 0 && c[i] > w[i] {
            let add = min(remW, c[i] - w[i])
            w[i] &+= add
            remW -= add
        }

        return (0..<n).map { (w[$0], c[$0] - w[$0]) }
    }

    /// 二维容量受限整数分配矩阵：将 M 个条目（进程或远端去向）按比例分配到 K 个 (hourTs, locationId) 分桶，
    /// 严格保证：1) 每个分桶 j 的列和 sum_i matrix[i][j] <= bucketCaps[j]；2) 每个条目 i 的行和精确守恒（<= itemTotals[i]）。
    static func apportionMatrix(itemTotals: [UInt64], bucketCaps: [UInt64]) -> [[UInt64]] {
        let m = itemTotals.count
        let k = bucketCaps.count
        guard m > 0 && k > 0 else {
            return Array(repeating: Array(repeating: 0, count: k), count: m)
        }
        let totalCap = bucketCaps.reduce(UInt64(0), &+)
        let rawItemSum = itemTotals.reduce(UInt64(0), &+)
        guard totalCap > 0 && rawItemSum > 0 else {
            return Array(repeating: Array(repeating: 0, count: k), count: m)
        }

        // 若条目之和超出总容量上限，先按最大余数法无损钳制到 totalCap
        var effItems = itemTotals
        if rawItemSum > totalCap {
            var scaled = itemTotals.map { min($0, UInt64((Double($0) * Double(totalCap)) / Double(rawItemSum))) }
            var remScale = totalCap - scaled.reduce(UInt64(0), &+)
            if remScale > 0 {
                let order = (0..<m).sorted { a, b in
                    let fa = (Double(itemTotals[a]) * Double(totalCap)) / Double(rawItemSum) - Double(scaled[a])
                    let fb = (Double(itemTotals[b]) * Double(totalCap)) / Double(rawItemSum) - Double(scaled[b])
                    return fa != fb ? (fa > fb) : (a < b)
                }
                for idx in order where remScale > 0 && scaled[idx] < itemTotals[idx] {
                    let add = min(remScale, itemTotals[idx] - scaled[idx])
                    scaled[idx] &+= add
                    remScale -= add
                }
            }
            effItems = scaled
        }

        if k == 1 {
            return effItems.map { [$0] }
        }

        var matrix = Array(repeating: Array(repeating: UInt64(0), count: k), count: m)
        var remItem = effItems
        var remBucket = bucketCaps
        var fractionalCells: [(i: Int, j: Int, frac: Double)] = []
        fractionalCells.reserveCapacity(m * k)

        for i in 0..<m where effItems[i] > 0 {
            for j in 0..<k where bucketCaps[j] > 0 {
                let ideal = (Double(effItems[i]) * Double(bucketCaps[j])) / Double(totalCap)
                let fl = min(remItem[i], min(remBucket[j], UInt64(ideal)))
                if fl > 0 {
                    matrix[i][j] = fl
                    remItem[i] -= fl
                    remBucket[j] -= fl
                }
                let frac = ideal - Double(fl)
                if frac > 0 {
                    fractionalCells.append((i, j, frac))
                }
            }
        }

        fractionalCells.sort { a, b in
            if a.frac != b.frac { return a.frac > b.frac }
            if a.i != b.i { return a.i < b.i }
            return a.j < b.j
        }
        for cell in fractionalCells {
            if remItem[cell.i] > 0 && remBucket[cell.j] > 0 {
                matrix[cell.i][cell.j] &+= 1
                remItem[cell.i] -= 1
                remBucket[cell.j] -= 1
            }
        }

        // 兜底扫尾（因每次扣减同时减少 remItem 与 remBucket，始终满足 sum(remItem) <= sum(remBucket)）
        var jCursor = 0
        for i in 0..<m {
            while remItem[i] > 0 && jCursor < k {
                if remBucket[jCursor] == 0 {
                    jCursor += 1
                    continue
                }
                let take = min(remItem[i], remBucket[jCursor])
                matrix[i][jCursor] &+= take
                remItem[i] -= take
                remBucket[jCursor] -= take
            }
        }
        return matrix
    }

    private func clampFlowToInterfaceBudget(
        _ res: inout FlowSampleOutput,
        budgetUp: UInt64,
        budgetDown: UInt64
    ) {
        let sumUp = res.wanUpDelta &+ res.lanUpDelta
        if sumUp > budgetUp && sumUp > 0 {
            let ratio = Double(budgetUp) / Double(sumUp)
            var newWanUp: UInt64 = 0
            var newLanUp: UInt64 = 0
            for key in res.processRecords.keys {
                if var rec = res.processRecords[key] {
                    rec.wanUp = UInt64(Double(rec.wanUp) * ratio)
                    rec.lanUp = UInt64(Double(rec.lanUp) * ratio)
                    newWanUp &+= rec.wanUp
                    newLanUp &+= rec.lanUp
                    res.processRecords[key] = rec
                }
            }
            for i in 0..<res.wanDestinationDeltas.count {
                res.wanDestinationDeltas[i].wanUp = UInt64(Double(res.wanDestinationDeltas[i].wanUp) * ratio)
            }
            res.wanUpDelta = min(newWanUp, budgetUp)
            res.lanUpDelta = min(newLanUp, budgetUp - res.wanUpDelta)
        }

        let sumDown = res.wanDownDelta &+ res.lanDownDelta
        if sumDown > budgetDown && sumDown > 0 {
            let ratio = Double(budgetDown) / Double(sumDown)
            var newWanDown: UInt64 = 0
            var newLanDown: UInt64 = 0
            for key in res.processRecords.keys {
                if var rec = res.processRecords[key] {
                    rec.wanDown = UInt64(Double(rec.wanDown) * ratio)
                    rec.lanDown = UInt64(Double(rec.lanDown) * ratio)
                    newWanDown &+= rec.wanDown
                    newLanDown &+= rec.lanDown
                    res.processRecords[key] = rec
                }
            }
            for i in 0..<res.wanDestinationDeltas.count {
                res.wanDestinationDeltas[i].wanDown = UInt64(Double(res.wanDestinationDeltas[i].wanDown) * ratio)
            }
            res.wanDownDelta = min(newWanDown, budgetDown)
            res.lanDownDelta = min(newLanDown, budgetDown - res.wanDownDelta)
        }
    }

    /// 首读和后续复核发现的停机差额使用同一个启动时间和位置，不挤占当前流量分配额度。
    private func recordStartupGapLocked(up: UInt64, down: UInt64) {
        guard up > 0 || down > 0 else { return }
        if startupLocationID == "loc_unattributed_gap" {
            _ = db.registerOrTouchLocation(DetectedNetworkLocation(
                locationId: startupLocationID, suggestedName: "停机期间网卡续算",
                ssid: "", gatewayIP: "", gatewayMAC: "",
                interfaceName: currentLocation.interfaceName, isHotspotLikely: true
            ))
        }
        let minute = Database.MinuteLocKey(ts: TimeBucket.startOfMinute(startupDate), locationId: startupLocationID)
        let hour = Database.HourLocKey(hourTs: TimeBucket.startOfHour(startupDate), locationId: startupLocationID)
        let bucket = TrafficBucket(totalUp: up, totalDown: down)
        pendingMinutes[minute, default: TrafficBucket()].add(bucket)
        pendingHours[hour, default: TrafficBucket()].add(bucket)
        pendingTodayHoursDirty = true
    }

    private func recordInterfaceDeltaLocked(_ res: InterfaceSampleResult, accumulateFlowBudget: Bool = true) {
        recordStartupGapLocked(up: res.startupGap.obytes, down: res.startupGap.ibytes)
        let up = res.liveUp, down = res.liveDown
        guard up > 0 || down > 0 else { return }

        let locId = currentLocation.locationId
        let minKey = Database.MinuteLocKey(ts: TimeBucket.startOfMinute(res.now), locationId: locId)
        let hrKey = Database.HourLocKey(hourTs: TimeBucket.startOfHour(res.now), locationId: locId)
        if accumulateFlowBudget {
            windowIfUpBudget &+= up
            windowIfDownBudget &+= down
            if let lastIdx = windowSliceShares.indices.last,
               windowSliceShares[lastIdx].minKey == minKey,
               windowSliceShares[lastIdx].hrKey == hrKey {
                windowSliceShares[lastIdx].up &+= up
                windowSliceShares[lastIdx].down &+= down
            } else {
                windowSliceShares.append(WindowBudgetSlice(minKey: minKey, hrKey: hrKey, up: up, down: down))
            }
        }
        let b = TrafficBucket(totalUp: up, totalDown: down)
        pendingMinutes[minKey, default: TrafficBucket()].add(b)
        pendingHours[hrKey, default: TrafficBucket()].add(b)
        pendingTodayHoursDirty = true
        sampledTraffic.obytes &+= res.liveUp
        sampledTraffic.ibytes &+= res.liveDown
    }

    private func recordFlowDeltaLocked(
        _ res: FlowSampleOutput,
        slices: [WindowBudgetSlice],
        fallbackLocationId: String,
        isIdle: Bool
    ) -> (eventApps: [UploadEventAppSlice], eventDests: [UploadEventDestSlice]) {
        guard !res.waitingForFrame else { return ([], []) }
        cachedNettopAvailable = res.nettopAvailable
        guard res.nettopAvailable else {
            clearLiveFlowLocked()
            return ([], [])
        }
        lastConnectionSampleAt = res.now
        cachedConnections = res.activeConnections
        let dt = max(0.2, res.dt)
        cachedLiveProxyRates = res.proxyClientDeltas.values.map { item in
            LiveProcessRateItem(
                process: item.process,
                displayName: AppResolver.shared.displayName(for: item.process, bundleId: item.bundleId, path: item.path),
                bundleId: item.bundleId, path: item.path,
                upRate: Double(item.upBytes) / dt, downRate: Double(item.downBytes) / dt,
                isProxied: true
            )
        }
        latestWanUpRate = Double(res.wanUpDelta) / dt
        latestWanDownRate = Double(res.wanDownDelta) / dt
        latestLanUpRate = Double(res.lanUpDelta) / dt
        latestLanDownRate = Double(res.lanDownDelta) / dt
        cachedProcessRates = LiveProcessRates(
            connections: cachedConnections, proxied: cachedLiveProxyRates,
            wanUp: latestWanUpRate, wanDown: latestWanDownRate
        )

        if !res.proxyClientDeltas.isEmpty {
            recentProxyClientSlices.append((res.now, res.proxyClientDeltas))
        }
        recentProxyClientSlices.removeAll { res.now.timeIntervalSince($0.ts) > 10.0 }

        let hasDelta = res.wanUpDelta > 0 || res.wanDownDelta > 0 || res.lanUpDelta > 0 || res.lanDownDelta > 0
        guard hasDelta else { return ([], []) }

        // 按窗口内各分钟/小时/位置物理分片容量精确分摊公网与局域网增量，确保跨午夜、跨整点、切网时每一桶均严格满足 wan + lan <= total
        var hrOrderedKeys: [Database.HourLocKey] = []
        var hrShareMap: [Database.HourLocKey: (wanUp: UInt64, wanDown: UInt64, lanUp: UInt64, lanDown: UInt64)] = [:]

        if !slices.isEmpty {
            let upShares = Self.apportionClassified(wan: res.wanUpDelta, lan: res.lanUpDelta, capacities: slices.map(\.up))
            let downShares = Self.apportionClassified(wan: res.wanDownDelta, lan: res.lanDownDelta, capacities: slices.map(\.down))

            for i in slices.indices {
                let wu = upShares[i].wan
                let lu = upShares[i].lan
                let wd = downShares[i].wan
                let ld = downShares[i].lan
                guard wu > 0 || lu > 0 || wd > 0 || ld > 0 else { continue }
                let b = TrafficBucket(
                    wanUp: wu,
                    wanDown: wd,
                    lanUp: lu,
                    lanDown: ld,
                    totalUp: 0,
                    totalDown: 0,
                    idleWanUp: isIdle ? wu : 0,
                    idleWanDown: isIdle ? wd : 0
                )
                pendingMinutes[slices[i].minKey, default: TrafficBucket()].add(b)
                pendingHours[slices[i].hrKey, default: TrafficBucket()].add(b)
                pendingTodayHoursDirty = true

                let hk = slices[i].hrKey
                if hrShareMap[hk] == nil {
                    hrOrderedKeys.append(hk)
                    hrShareMap[hk] = (wu, wd, lu, ld)
                } else if var ex = hrShareMap[hk] {
                    ex.wanUp &+= wu
                    ex.wanDown &+= wd
                    ex.lanUp &+= lu
                    ex.lanDown &+= ld
                    hrShareMap[hk] = ex
                }
            }
        } else {
            let minKey = Database.MinuteLocKey(ts: TimeBucket.startOfMinute(res.now), locationId: fallbackLocationId)
            let hrKey = Database.HourLocKey(hourTs: TimeBucket.startOfHour(res.now), locationId: fallbackLocationId)
            let b = TrafficBucket(
                wanUp: res.wanUpDelta,
                wanDown: res.wanDownDelta,
                lanUp: res.lanUpDelta,
                lanDown: res.lanDownDelta,
                totalUp: 0,
                totalDown: 0,
                idleWanUp: isIdle ? res.wanUpDelta : 0,
                idleWanDown: isIdle ? res.wanDownDelta : 0
            )
            pendingMinutes[minKey, default: TrafficBucket()].add(b)
            pendingHours[hrKey, default: TrafficBucket()].add(b)
            pendingTodayHoursDirty = true
            hrOrderedKeys = [hrKey]
            hrShareMap[hrKey] = (res.wanUpDelta, res.wanDownDelta, res.lanUpDelta, res.lanDownDelta)
        }

        if hrOrderedKeys.isEmpty {
            let hrKey = Database.HourLocKey(hourTs: TimeBucket.startOfHour(res.now), locationId: fallbackLocationId)
            hrOrderedKeys = [hrKey]
            hrShareMap[hrKey] = (res.wanUpDelta, res.wanDownDelta, res.lanUpDelta, res.lanDownDelta)
        }

        var eventAppsByName: [String: UploadEventAppSlice] = [:]
        func mergeEventAppSlice(_ s: UploadEventAppSlice) {
            guard s.bytes > 0 else { return }
            if let ex = eventAppsByName[s.displayName] {
                eventAppsByName[s.displayName] = UploadEventAppSlice(
                    process: ex.process,
                    displayName: ex.displayName,
                    bundleId: ex.bundleId.isEmpty ? s.bundleId : ex.bundleId,
                    path: ex.path.isEmpty ? s.path : ex.path,
                    bytes: ex.bytes &+ s.bytes,
                    isProxied: ex.isProxied || s.isProxied
                )
            } else {
                eventAppsByName[s.displayName] = s
            }
        }

        // 按二维受限容量矩阵将进程流量分摊到各 (hourTs, locationId) 分桶，严格保证每个桶的应用之和 <= 该桶公网/局域网容量，杜绝尾差越界灌入尾桶
        let sortedProcEntries = res.processRecords
            .filter { $0.value.wanUp > 0 || $0.value.wanDown > 0 || $0.value.lanUp > 0 || $0.value.lanDown > 0 }
            .sorted { $0.key < $1.key }
        let bucketWanUpCaps = hrOrderedKeys.map { hrShareMap[$0]?.wanUp ?? 0 }
        let bucketWanDownCaps = hrOrderedKeys.map { hrShareMap[$0]?.wanDown ?? 0 }
        let bucketLanUpCaps = hrOrderedKeys.map { hrShareMap[$0]?.lanUp ?? 0 }
        let bucketLanDownCaps = hrOrderedKeys.map { hrShareMap[$0]?.lanDown ?? 0 }

        let procWanUpMat = Self.apportionMatrix(itemTotals: sortedProcEntries.map(\.value.wanUp), bucketCaps: bucketWanUpCaps)
        let procWanDownMat = Self.apportionMatrix(itemTotals: sortedProcEntries.map(\.value.wanDown), bucketCaps: bucketWanDownCaps)
        let procLanUpMat = Self.apportionMatrix(itemTotals: sortedProcEntries.map(\.value.lanUp), bucketCaps: bucketLanUpCaps)
        let procLanDownMat = Self.apportionMatrix(itemTotals: sortedProcEntries.map(\.value.lanDown), bucketCaps: bucketLanDownCaps)

        for (hIdx, hrKey) in hrOrderedKeys.enumerated() {
            var procMap = pendingProcHours[hrKey] ?? [:]
            var activeProxyCoresInHour: [(proc: String, wanUp: UInt64, wanDown: UInt64)] = []

            for (pIdx, entry) in sortedProcEntries.enumerated() {
                let proc = entry.key
                let rec = entry.value
                let pWanUp = procWanUpMat[pIdx][hIdx]
                let pWanDown = procWanDownMat[pIdx][hIdx]
                let pLanUp = procLanUpMat[pIdx][hIdx]
                let pLanDown = procLanDownMat[pIdx][hIdx]
                guard pWanUp > 0 || pWanDown > 0 || pLanUp > 0 || pLanDown > 0 else { continue }

                var cur = procMap[proc] ?? Database.ProcessDeltaRecord(
                    process: proc,
                    bundleId: rec.bundleId,
                    path: rec.path
                )
                if cur.bundleId.isEmpty && !rec.bundleId.isEmpty { cur.bundleId = rec.bundleId }
                if cur.path.isEmpty && !rec.path.isEmpty { cur.path = rec.path }
                cur.wanUp &+= pWanUp
                cur.wanDown &+= pWanDown
                cur.lanUp &+= pLanUp
                cur.lanDown &+= pLanDown
                if isIdle { cur.idleWanUp &+= pWanUp }
                procMap[proc] = cur

                if ProxyDetector.isProxyCore(proc) {
                    if pWanUp > 0 || pWanDown > 0 {
                        activeProxyCoresInHour.append((proc: proc, wanUp: pWanUp, wanDown: pWanDown))
                    }
                } else if pWanUp > 0 {
                    let disp = AppResolver.shared.displayName(for: proc, bundleId: rec.bundleId, path: rec.path)
                    mergeEventAppSlice(UploadEventAppSlice(
                        process: proc,
                        displayName: disp,
                        bundleId: rec.bundleId,
                        path: rec.path,
                        bytes: pWanUp,
                        isProxied: false
                    ))
                }
            }
            pendingProcHours[hrKey] = procMap
            pendingTodayProcsDirty = true

            // 合并处理本小时分片内的全部活跃代理核心（消除多代理核心并发时对每个核心各分配 100% 客户端增量）
            if !activeProxyCoresInHour.isEmpty {
                let attributedSlices = attributeProxyPoolLocked(
                    hrKey: hrKey,
                    proxyCores: activeProxyCoresInHour,
                    isIdle: isIdle,
                    immediateClients: res.proxyClientDeltas
                )
                for s in attributedSlices {
                    mergeEventAppSlice(s)
                }
            }
        }

        // A4: 记录公网远端去向（内存待刷期间按独立 sampleRemoteIP 分键隔离，避免同 /24 不同主机的 PTR 互相抢占；跨整点/切网同样按二维受限矩阵分摊）
        let nowTs = Int(res.now.timeIntervalSince1970)
        var eventDestsByKey: [String: UploadEventDestSlice] = [:]
        func mergeEventDestSlice(_ d: UploadEventDestSlice) {
            guard d.bytes > 0 else { return }
            if let ex = eventDestsByKey[d.destKey] {
                eventDestsByKey[d.destKey] = UploadEventDestSlice(
                    destKey: ex.destKey,
                    serviceName: ex.serviceName.isEmpty ? d.serviceName : ex.serviceName,
                    bytes: ex.bytes &+ d.bytes,
                    isProxied: ex.isProxied || d.isProxied
                )
            } else {
                eventDestsByKey[d.destKey] = d
            }
        }

        var rawDestItemsMap: [String: Database.DestinationDeltaRecord] = [:]
        func accumulateSampleDest(_ rec: Database.DestinationDeltaRecord) {
            guard rec.wanUp > 0 || rec.wanDown > 0 else { return }
            // 以 sampleRemoteIP 参与内存键，确保落盘前每个远端主机只接受其自身 IP 的 PTR 反向解析标签升级
            let pendingKey = "\(rec.destKey)|\(rec.sampleRemoteIP)|\(rec.appProcess)"
            if var ex = rawDestItemsMap[pendingKey] {
                ex.wanUp &+= rec.wanUp
                ex.wanDown &+= rec.wanDown
                if ex.serviceName.isEmpty && !rec.serviceName.isEmpty { ex.serviceName = rec.serviceName }
                if ex.bundleId.isEmpty && !rec.bundleId.isEmpty { ex.bundleId = rec.bundleId }
                ex.isProxied = ex.isProxied || rec.isProxied
                ex.seenTs = max(ex.seenTs, rec.seenTs)
                rawDestItemsMap[pendingKey] = ex
            } else {
                rawDestItemsMap[pendingKey] = rec
            }
        }

        for d in res.wanDestinationDeltas where (d.wanUp > 0 || d.wanDown > 0) {
            let isFakeTarget = LANClassifier.isFakeIP(d.remoteIP)
            let ptr = isFakeTarget ? nil : ReverseDNSResolver.shared.cachedHostname(for: d.remoteIP, enabled: settings.reverseDNSEnabled)
            let norm = DestinationAnalyzer.normalizeDestination(remoteIP: d.remoteIP, ptrHost: ptr)

            if d.isProxyCore {
                let activeClients = !res.proxyClientDeltas.isEmpty
                    ? res.proxyClientDeltas
                    : (recentProxyClientSlices.last?.clients ?? [:])
                let clientSumTotal = activeClients.values.reduce(UInt64(0)) { $0 &+ $1.upBytes &+ $1.downBytes }
                var attributedUp: UInt64 = 0
                var attributedDown: UInt64 = 0

                if clientSumTotal > 0 {
                    for (_, cli) in activeClients where (!cli.targetHints.isEmpty || !cli.remoteHintIP.isEmpty) && (cli.upBytes > 0 || cli.downBytes > 0) {
                        let weight = Double(cli.upBytes &+ cli.downBytes) / Double(clientSumTotal)
                        let shareUp = UInt64(Double(d.wanUp) * weight)
                        let shareDown = UInt64(Double(d.wanDown) * weight)
                        guard (shareUp &+ shareDown) >= 256 else { continue }

                        if !cli.targetHints.isEmpty {
                            let hintSum = max(1, cli.targetHints.values.reduce(UInt64(0)) { $0 &+ $1.upBytes &+ $1.downBytes })
                            var cliAttrUp: UInt64 = 0
                            var cliAttrDown: UInt64 = 0
                            for (_, hint) in cli.targetHints {
                                let hFrac = Double(hint.upBytes &+ hint.downBytes) / Double(hintSum)
                                let hUp = UInt64(Double(shareUp) * hFrac)
                                let hDown = UInt64(Double(shareDown) * hFrac)
                                guard (hUp &+ hDown) >= 128 else { continue }

                                let resolvedHost: String? = !hint.host.isEmpty
                                    ? hint.host
                                    : (hint.ip.isEmpty ? nil : ReverseDNSResolver.shared.cachedHostname(for: hint.ip, enabled: settings.reverseDNSEnabled))
                                let cNorm = DestinationAnalyzer.normalizeDestination(
                                    remoteIP: hint.ip.isEmpty ? d.remoteIP : hint.ip,
                                    ptrHost: resolvedHost
                                )
                                let effDest = cNorm.destKey
                                let effSvc = cNorm.serviceName
                                let effProxied = resolvedHost == nil && cNorm.serviceName.isEmpty

                                accumulateSampleDest(Database.DestinationDeltaRecord(
                                    destKey: effDest,
                                    serviceName: effSvc,
                                    isProxied: effProxied,
                                    appProcess: cli.process,
                                    bundleId: cli.bundleId,
                                    wanUp: hUp,
                                    wanDown: hDown,
                                    seenTs: nowTs,
                                    sampleRemoteIP: (!hint.ip.isEmpty && !LANClassifier.isFakeIP(hint.ip)) ? hint.ip : ""
                                ))
                                cliAttrUp &+= hUp
                                cliAttrDown &+= hDown
                                if hUp > 0 {
                                    mergeEventDestSlice(UploadEventDestSlice(destKey: effDest, serviceName: effSvc, bytes: hUp, isProxied: effProxied))
                                }
                            }
                            attributedUp &+= cliAttrUp
                            attributedDown &+= cliAttrDown
                        } else {
                            let cPtr = ReverseDNSResolver.shared.cachedHostname(for: cli.remoteHintIP, enabled: settings.reverseDNSEnabled)
                            let cNorm = DestinationAnalyzer.normalizeDestination(remoteIP: cli.remoteHintIP, ptrHost: cPtr)
                            let effDest = cNorm.destKey
                            let effSvc = cNorm.serviceName
                            let effProxied = cPtr == nil && cNorm.serviceName.isEmpty

                            accumulateSampleDest(Database.DestinationDeltaRecord(
                                destKey: effDest,
                                serviceName: effSvc,
                                isProxied: effProxied,
                                appProcess: cli.process,
                                bundleId: cli.bundleId,
                                wanUp: shareUp,
                                wanDown: shareDown,
                                seenTs: nowTs,
                                sampleRemoteIP: LANClassifier.isFakeIP(cli.remoteHintIP) ? "" : cli.remoteHintIP
                            ))
                            attributedUp &+= shareUp
                            attributedDown &+= shareDown

                            if shareUp > 0 {
                                mergeEventDestSlice(UploadEventDestSlice(destKey: effDest, serviceName: effSvc, bytes: shareUp, isProxied: effProxied))
                            }
                        }
                    }
                }

                let remUp = d.wanUp > attributedUp ? (d.wanUp - attributedUp) : 0
                let remDown = d.wanDown > attributedDown ? (d.wanDown - attributedDown) : 0
                if (remUp &+ remDown) >= 256 {
                    let proxyDest = "\(norm.destKey) (代理节点)"
                    let topOpaqueClient = activeClients.values
                        .filter { $0.remoteHintIP.isEmpty && ($0.upBytes &+ $0.downBytes) >= 1024 }
                        .max(by: { ($0.upBytes &+ $0.downBytes) < ($1.upBytes &+ $1.downBytes) })
                    let ownerProc = topOpaqueClient?.process ?? d.process
                    let ownerBundle = topOpaqueClient?.bundleId ?? d.bundleId
                    accumulateSampleDest(Database.DestinationDeltaRecord(
                        destKey: proxyDest,
                        serviceName: norm.serviceName,
                        isProxied: true,
                        appProcess: ownerProc,
                        bundleId: ownerBundle,
                        wanUp: remUp,
                        wanDown: remDown,
                        seenTs: nowTs,
                        sampleRemoteIP: isFakeTarget ? "" : d.remoteIP
                    ))
                    if remUp > 0 {
                        mergeEventDestSlice(UploadEventDestSlice(destKey: proxyDest, serviceName: norm.serviceName, bytes: remUp, isProxied: true))
                    }
                }
            } else {
                accumulateSampleDest(Database.DestinationDeltaRecord(
                    destKey: norm.destKey,
                    serviceName: norm.serviceName,
                    isProxied: false,
                    appProcess: d.process,
                    bundleId: d.bundleId,
                    wanUp: d.wanUp,
                    wanDown: d.wanDown,
                    seenTs: nowTs,
                    sampleRemoteIP: isFakeTarget ? "" : d.remoteIP
                ))
                if d.wanUp > 0 {
                    mergeEventDestSlice(UploadEventDestSlice(destKey: norm.destKey, serviceName: norm.serviceName, bytes: d.wanUp, isProxied: false))
                }
            }
        }

        if !rawDestItemsMap.isEmpty {
            let sortedDestEntries = rawDestItemsMap.sorted { $0.key < $1.key }
            let destUpMat = Self.apportionMatrix(itemTotals: sortedDestEntries.map(\.value.wanUp), bucketCaps: bucketWanUpCaps)
            let destDownMat = Self.apportionMatrix(itemTotals: sortedDestEntries.map(\.value.wanDown), bucketCaps: bucketWanDownCaps)

            for (hIdx, hrKey) in hrOrderedKeys.enumerated() {
                var destMap = pendingDestHours[hrKey] ?? [:]
                for (dIdx, dEntry) in sortedDestEntries.enumerated() {
                    let du = destUpMat[dIdx][hIdx]
                    let dd = destDownMat[dIdx][hIdx]
                    guard du > 0 || dd > 0 else { continue }
                    let pendingKey = dEntry.key
                    let src = dEntry.value
                    if var curD = destMap[pendingKey] {
                        curD.wanUp &+= du
                        curD.wanDown &+= dd
                        if curD.serviceName.isEmpty && !src.serviceName.isEmpty { curD.serviceName = src.serviceName }
                        if curD.bundleId.isEmpty && !src.bundleId.isEmpty { curD.bundleId = src.bundleId }
                        curD.isProxied = curD.isProxied || src.isProxied
                        curD.seenTs = max(curD.seenTs, src.seenTs)
                        destMap[pendingKey] = curD
                    } else {
                        var fresh = src
                        fresh.wanUp = du
                        fresh.wanDown = dd
                        destMap[pendingKey] = fresh
                    }
                }
                pendingDestHours[hrKey] = destMap
            }
        }

        return (Array(eventAppsByName.values), Array(eventDestsByKey.values))
    }

    private func attributeProxyPoolLocked(
        hrKey: Database.HourLocKey,
        proxyCores: [(proc: String, wanUp: UInt64, wanDown: UInt64)],
        isIdle: Bool,
        immediateClients: [String: ProxyClientSampleDelta]
    ) -> [UploadEventAppSlice] {
        var rollingClients: [String: ProxyClientSampleDelta] = [:]
        for slice in recentProxyClientSlices {
            for (app, d) in slice.clients {
                var cur = rollingClients[app] ?? ProxyClientSampleDelta(process: app, bundleId: d.bundleId, path: d.path)
                if cur.bundleId.isEmpty && !d.bundleId.isEmpty { cur.bundleId = d.bundleId }
                if cur.path.isEmpty && !d.path.isEmpty { cur.path = d.path }
                cur.upBytes &+= d.upBytes
                cur.downBytes &+= d.downBytes
                rollingClients[app] = cur
            }
        }

        var attrMap = pendingProxyAttrHours[hrKey] ?? [:]
        var eventSlices: [UploadEventAppSlice] = []

        func distributeAcrossPool(isUpload: Bool) {
            let activeCores = proxyCores.filter { (isUpload ? $0.wanUp : $0.wanDown) > 0 }
            let poolTotal = activeCores.reduce(UInt64(0)) { $0 &+ (isUpload ? $1.wanUp : $1.wanDown) }
            guard poolTotal > 0 else { return }

            let immSum = immediateClients.values.reduce(UInt64(0)) { $0 &+ (isUpload ? $1.upBytes : $1.downBytes) }
            let sourceMap = immSum > 0 ? immediateClients : rollingClients
            let weightSum = sourceMap.values.reduce(UInt64(0)) { $0 &+ (isUpload ? $1.upBytes : $1.downBytes) }

            if weightSum > 0 {
                let sortedApps = sourceMap.values
                    .filter { (isUpload ? $0.upBytes : $0.downBytes) > 0 }
                    .sorted { (isUpload ? $0.upBytes : $0.downBytes) > (isUpload ? $1.upBytes : $1.downBytes) }

                // 先对代理总池统一计算一次各客户端总配额，再按各代理核心物理占比拆分落账（严格保证每个核心内分配和 <= 核心物理量）
                var clientPoolShares: [(client: ProxyClientSampleDelta, bytes: UInt64)] = []
                var poolAllocated: UInt64 = 0
                for (idx, client) in sortedApps.enumerated() {
                    let w = isUpload ? client.upBytes : client.downBytes
                    let share: UInt64
                    if idx == sortedApps.count - 1 {
                        share = poolTotal > poolAllocated ? (poolTotal - poolAllocated) : 0
                    } else {
                        share = UInt64((Double(poolTotal) * Double(w)) / Double(weightSum))
                    }
                    poolAllocated &+= share
                    if share > 0 {
                        clientPoolShares.append((client, share))
                        if isUpload {
                            let disp = AppResolver.shared.displayName(for: client.process, bundleId: client.bundleId, path: client.path)
                            eventSlices.append(UploadEventAppSlice(
                                process: client.process,
                                displayName: disp,
                                bundleId: client.bundleId,
                                path: client.path,
                                bytes: share,
                                isProxied: true
                            ))
                        }
                    }
                }

                var coreRemaining: [String: UInt64] = [:]
                for c in activeCores {
                    coreRemaining[c.proc, default: 0] &+= (isUpload ? c.wanUp : c.wanDown)
                }

                for (client, totalShare) in clientPoolShares {
                    var clientRem = totalShare
                    for (cIdx, core) in activeCores.enumerated() {
                        let coreCap = coreRemaining[core.proc] ?? 0
                        guard coreCap > 0 && clientRem > 0 else { continue }
                        let coreOrig = isUpload ? core.wanUp : core.wanDown
                        let rawPiece: UInt64
                        if cIdx == activeCores.count - 1 {
                            rawPiece = min(coreCap, clientRem)
                        } else {
                            rawPiece = min(coreCap, min(clientRem, UInt64((Double(totalShare) * Double(coreOrig)) / Double(poolTotal))))
                        }
                        guard rawPiece > 0 else { continue }
                        coreRemaining[core.proc] = coreCap - rawPiece
                        clientRem -= rawPiece

                        let key = "\(core.proc)|\(client.process)"
                        var rec = attrMap[key] ?? Database.ProxyAttributionRecord(
                            proxyProcess: core.proc,
                            appProcess: client.process,
                            bundleId: client.bundleId,
                            path: client.path
                        )
                        if rec.bundleId.isEmpty && !client.bundleId.isEmpty { rec.bundleId = client.bundleId }
                        if rec.path.isEmpty && !client.path.isEmpty { rec.path = client.path }
                        if isUpload {
                            rec.estWanUp &+= rawPiece
                            if isIdle { rec.estIdleWanUp &+= rawPiece }
                        } else {
                            rec.estWanDown &+= rawPiece
                        }
                        attrMap[key] = rec
                    }
                    // 若因整数截断有极微量余数，填入仍有剩余容量的核心
                    if clientRem > 0 {
                        for core in activeCores where clientRem > 0 {
                            let avail = coreRemaining[core.proc] ?? 0
                            guard avail > 0 else { continue }
                            let add = min(avail, clientRem)
                            coreRemaining[core.proc] = avail - add
                            clientRem -= add
                            let key = "\(core.proc)|\(client.process)"
                            var rec = attrMap[key] ?? Database.ProxyAttributionRecord(
                                proxyProcess: core.proc,
                                appProcess: client.process,
                                bundleId: client.bundleId,
                                path: client.path
                            )
                            if isUpload {
                                rec.estWanUp &+= add
                                if isIdle { rec.estIdleWanUp &+= add }
                            } else {
                                rec.estWanDown &+= add
                            }
                            attrMap[key] = rec
                        }
                    }
                }
            } else {
                let selfProc = "__proxy_direct__"
                for core in activeCores {
                    let amt = isUpload ? core.wanUp : core.wanDown
                    guard amt > 0 else { continue }
                    let key = "\(core.proc)|\(selfProc)"
                    var rec = attrMap[key] ?? Database.ProxyAttributionRecord(
                        proxyProcess: core.proc,
                        appProcess: selfProc,
                        bundleId: "",
                        path: ""
                    )
                    if isUpload {
                        rec.estWanUp &+= amt
                        if isIdle { rec.estIdleWanUp &+= amt }
                        let disp = AppResolver.shared.displayName(for: core.proc)
                        eventSlices.append(UploadEventAppSlice(
                            process: core.proc,
                            displayName: disp,
                            bundleId: "",
                            path: "",
                            bytes: amt,
                            isProxied: true
                        ))
                    } else {
                        rec.estWanDown &+= amt
                    }
                    attrMap[key] = rec
                }
            }
        }

        distributeAcrossPool(isUpload: true)
        distributeAcrossPool(isUpload: false)
        pendingProxyAttrHours[hrKey] = attrMap
        pendingTodayAttrsDirty = true
        return eventSlices
    }

    private func buildUpgradedDestinationsForFlushLocked() -> [Database.HourLocKey: [String: Database.DestinationDeltaRecord]] {
        guard !pendingDestHours.isEmpty else { return [:] }
        let useRDNS = settings.reverseDNSEnabled
        var resolved: [Database.HourLocKey: [String: Database.DestinationDeltaRecord]] = [:]
        resolved.reserveCapacity(pendingDestHours.count)

        for (hrKey, dMap) in pendingDestHours where !dMap.isEmpty {
            var upgradedMap: [String: Database.DestinationDeltaRecord] = [:]
            upgradedMap.reserveCapacity(dMap.count)
            for (_, var rec) in dMap {
                if useRDNS,
                   !rec.sampleRemoteIP.isEmpty,
                   rec.destKey.contains("/"),
                   let ptr = ReverseDNSResolver.shared.cachedHostname(for: rec.sampleRemoteIP, enabled: true),
                   !ptr.isEmpty {
                    let norm = DestinationAnalyzer.normalizeDestination(remoteIP: rec.sampleRemoteIP, ptrHost: ptr)
                    if !norm.destKey.contains("/") {
                        let hasProxyNodeSuffix = rec.destKey.hasSuffix(" (代理节点)")
                        rec.destKey = hasProxyNodeSuffix ? "\(norm.destKey) (代理节点)" : norm.destKey
                        if !norm.serviceName.isEmpty {
                            rec.serviceName = norm.serviceName
                        }
                        if !hasProxyNodeSuffix {
                            rec.isProxied = false
                        }
                    }
                }
                let mergedKey = "\(rec.destKey)|\(rec.appProcess)"
                if var ex = upgradedMap[mergedKey] {
                    ex.wanUp &+= rec.wanUp
                    ex.wanDown &+= rec.wanDown
                    if ex.serviceName.isEmpty && !rec.serviceName.isEmpty { ex.serviceName = rec.serviceName }
                    if ex.bundleId.isEmpty && !rec.bundleId.isEmpty { ex.bundleId = rec.bundleId }
                    if ex.sampleRemoteIP.isEmpty && !rec.sampleRemoteIP.isEmpty { ex.sampleRemoteIP = rec.sampleRemoteIP }
                    ex.isProxied = ex.isProxied || rec.isProxied
                    ex.seenTs = max(ex.seenTs, rec.seenTs)
                    upgradedMap[mergedKey] = ex
                } else {
                    upgradedMap[mergedKey] = rec
                }
            }
            resolved[hrKey] = upgradedMap
        }
        return resolved
    }

    @discardableResult
    private func flushLocked() -> Bool {
        let destHoursToFlush = buildUpgradedDestinationsForFlushLocked()
        let committed = db.flushBatch(
            minutes: pendingMinutes,
            hours: pendingHours,
            procHours: pendingProcHours,
            proxyAttrHours: pendingProxyAttrHours,
            destHours: destHoursToFlush,
            bootTime: interfaceSampler.bootTime,
            ifLast: interfaceSampler.ifLastDictionary,
            lastLocationId: currentLocation.locationId
        )
        // 仅当 SQLite 事务完整提交成功时才清空待落盘内存字典；锁冲突或磁盘异常时完整保留批次等待下次重试
        if committed {
            pendingMinutes.removeAll(keepingCapacity: true)
            pendingHours.removeAll(keepingCapacity: true)
            pendingProcHours.removeAll(keepingCapacity: true)
            pendingProxyAttrHours.removeAll(keepingCapacity: true)
            pendingDestHours.removeAll(keepingCapacity: true)
            pendingTodayHoursDirty = true
            pendingTodayProcsDirty = true
            pendingTodayAttrsDirty = true
        }
        return committed
    }

    #if NETMETER_TESTS
    /// 在真实采集队列上回放离线样本，复用正式的缓存、账本、设置同步和快照发布路径。
    @discardableResult
    func replaySample(
        interface: InterfaceSampleResult? = nil, flow: FlowSampleOutput? = nil,
        location: NetworkLocationRecord? = nil, history: [RatePoint]? = nil
    ) -> CollectorLiveSnapshot {
        queue.sync {
            if let location { currentLocation = location }
            if let history { rateRing = history }
            if let interface { recordInterfaceDeltaLocked(interface) }
            if let flow {
                _ = recordFlowDeltaLocked(flow, slices: [], fallbackLocationId: currentLocation.locationId, isIdle: false)
            }
            return emitSnapshotLocked(
                totalUpRate: interface?.totalUpRate ?? 0, totalDownRate: interface?.totalDownRate ?? 0,
                isIdle: false, didFlush: false
            )
        }
    }
    #endif

    @discardableResult
    private func emitSnapshotLocked(totalUpRate: Double, totalDownRate: Double, isIdle: Bool, didFlush: Bool) -> CollectorLiveSnapshot {
        let now = Date()
        // 自适应模式最长间隔为 20 秒。流停滞或进入后台极低功耗时不再发布旧连接。
        if (!isUIVisible && settings.flowRefreshMode == .ultraLowPower)
            || lastConnectionSampleAt.map({ now.timeIntervalSince($0) > 30 }) == true {
            clearLiveFlowLocked()
        }
        let dayStart = TimeBucket.startOfDay(now)
        let dayEnd = TimeBucket.endOfDay(now)
        if cachedPendingDayStart != dayStart {
            cachedPendingDayStart = dayStart
            pendingTodayHoursDirty = true
            pendingTodayProcsDirty = true
            pendingTodayAttrsDirty = true
        }

        let includeFullUI = isUIVisible || didFlush
        let includePendingTotals = includeFullUI || settings.alertsEnabled || settings.alertIdleSummaryEnabled
        if pendingTodayHoursDirty && includePendingTotals {
            cachedPendingTodayByLoc.removeAll(keepingCapacity: true)
            for (k, b) in pendingHours where k.hourTs >= dayStart && k.hourTs < dayEnd {
                cachedPendingTodayByLoc[k.locationId, default: TrafficBucket()].add(b)
            }
            pendingTodayHoursDirty = false
        }

        if pendingTodayProcsDirty && includeFullUI {
            cachedPendingProcsByLoc.removeAll(keepingCapacity: true)
            for (k, pMap) in pendingProcHours where k.hourTs >= dayStart && k.hourTs < dayEnd {
                var locMap = cachedPendingProcsByLoc[k.locationId] ?? [:]
                for (proc, rec) in pMap {
                    var cur = locMap[proc] ?? Database.ProcessDeltaRecord(process: proc, bundleId: rec.bundleId, path: rec.path)
                    if cur.bundleId.isEmpty && !rec.bundleId.isEmpty { cur.bundleId = rec.bundleId }
                    if cur.path.isEmpty && !rec.path.isEmpty { cur.path = rec.path }
                    cur.wanUp &+= rec.wanUp
                    cur.wanDown &+= rec.wanDown
                    cur.lanUp &+= rec.lanUp
                    cur.lanDown &+= rec.lanDown
                    cur.idleWanUp &+= rec.idleWanUp
                    locMap[proc] = cur
                }
                cachedPendingProcsByLoc[k.locationId] = locMap
            }
            pendingTodayProcsDirty = false
        }

        if pendingTodayAttrsDirty && includeFullUI {
            cachedPendingAttrsByLoc.removeAll(keepingCapacity: true)
            for (k, aMap) in pendingProxyAttrHours where k.hourTs >= dayStart && k.hourTs < dayEnd {
                var locMap = cachedPendingAttrsByLoc[k.locationId] ?? [:]
                for (key, rec) in aMap {
                    var cur = locMap[key] ?? Database.ProxyAttributionRecord(
                        proxyProcess: rec.proxyProcess,
                        appProcess: rec.appProcess,
                        bundleId: rec.bundleId,
                        path: rec.path
                    )
                    if cur.bundleId.isEmpty && !rec.bundleId.isEmpty { cur.bundleId = rec.bundleId }
                    if cur.path.isEmpty && !rec.path.isEmpty { cur.path = rec.path }
                    cur.estWanUp &+= rec.estWanUp
                    cur.estWanDown &+= rec.estWanDown
                    cur.estIdleWanUp &+= rec.estIdleWanUp
                    locMap[key] = cur
                }
                cachedPendingAttrsByLoc[k.locationId] = locMap
            }
            pendingTodayAttrsDirty = false
        }

        let menuHistory = settings.menuBarMode == .graphAndDualLine && !includeFullUI
        let lastPt = rateRing.last
        let snap = CollectorLiveSnapshot(
            timestamp: now,
            activeLocation: currentLocation,
            isUserIdle: isIdle,
            totalUpRate: totalUpRate,
            totalDownRate: totalDownRate,
            wanUpRate: lastPt?.wanUpRate ?? 0,
            wanDownRate: lastPt?.wanDownRate ?? 0,
            lanUpRate: lastPt?.lanUpRate ?? 0,
            lanDownRate: lastPt?.lanDownRate ?? 0,
            rateHistory: includeFullUI ? rateRing : (menuHistory ? Array(rateRing.suffix(MenuBarDisplayMode.spectrumBarCount)) : []),
            pendingTodayByLoc: includePendingTotals ? cachedPendingTodayByLoc : [:],
            pendingTodayProcsByLoc: includeFullUI ? cachedPendingProcsByLoc : [:],
            pendingTodayProxyAttrsByLoc: includeFullUI ? cachedPendingAttrsByLoc : [:],
            ongoingEvent: latestOngoingEvent,
            activeConnections: includeFullUI ? cachedConnections : [],
            liveProxiedClientRates: includeFullUI ? cachedLiveProxyRates : [],
            sampledProcessRates: (includeFullUI || settings.alertNewProcessHeavyTrafficEnabled || settings.hotspotGuardEnabled)
                ? cachedProcessRates : nil,
            discoveredProxyPorts: cachedDiscoveredProxyPorts,
            nettopAvailable: cachedNettopAvailable,
            lastConnectionSampleAt: lastConnectionSampleAt,
            networkSummary: cachedNetwork,
            cumulative64: interfaceSampler.cumulative64,
            bootTime: interfaceSampler.bootTime,
            sinceDate: sinceDate,
            sampledTraffic: sampledTraffic
        )
        onSnapshot?(snap, didFlush)
        return snap
    }
}
