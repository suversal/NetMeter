import Foundation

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
    let discoveredProxyPorts: [Int]
    let nettopAvailable: Bool
    let networkSummary: NetworkSummary
    let cumulative64: [String: IfStat]
    let bootTime: Int
    let sinceDate: Date
}

/// 后台采集协调器（v3：集成位置识别 A7、无人值守检测 A3、去向聚合 A4、上传突发事件检测 A2 与代理流量归因）
final class TrafficCollector: @unchecked Sendable {
    private let db: Database
    private let queue = DispatchQueue(label: "com.local.netmeter.collector", qos: .utility)
    private let interfaceSampler = InterfaceSampler()
    private let flowSampler = FlowSampler()
    private let eventDetector = UploadEventDetector()

    private var interfaceTimer: DispatchSourceTimer?
    private var flushTimer: DispatchSourceTimer?

    private var settings: AppSettingsData
    private var customRules: [CIDRRule] = []
    private var sinceDate: Date = Date()

    private var currentLocation = NetworkLocationRecord(
        locationId: "loc_home_default",
        name: "家里（默认）",
        ssid: "",
        gatewayMAC: "",
        interfaceName: "en0",
        includeInISP: true,
        createdTs: Int(Date().timeIntervalSince1970),
        lastSeenTs: Int(Date().timeIntervalSince1970)
    )

    private var windowIfUpBudget: UInt64 = 0
    private var windowIfDownBudget: UInt64 = 0
    private var recentProxyClientSlices: [(ts: Date, clients: [String: ProxyClientSampleDelta])] = []

    private var latestWanUpRate: Double = 0
    private var latestWanDownRate: Double = 0
    private var latestLanUpRate: Double = 0
    private var latestLanDownRate: Double = 0
    private var latestOngoingEvent: UploadEventRecord? = nil
    private var lastFlowSampleAt: Date = .distantPast
    private var isFlowSampling = false

    private var rateRing: [RatePoint] = []
    private let maxRingPoints = 300

    private var pendingMinutes: [Database.MinuteLocKey: TrafficBucket] = [:]
    private var pendingHours: [Database.HourLocKey: TrafficBucket] = [:]
    private var pendingProcHours: [Database.HourLocKey: [String: Database.ProcessDeltaRecord]] = [:]
    private var pendingProxyAttrHours: [Database.HourLocKey: [String: Database.ProxyAttributionRecord]] = [:]
    private var pendingDestHours: [Database.HourLocKey: [String: Database.DestinationDeltaRecord]] = [:]

    private var cachedConnections: [ActiveConnection] = []
    private var cachedLiveProxyRates: [LiveProcessRateItem] = []
    private var cachedNetwork: NetworkSummary = .placeholder
    private var lastNetworkCheckAt: Date = .distantPast
    private var lastPruneAt: Date = Date()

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
            self.flowSampler.establishInitialBaseline(customRules: self.customRules)
            self.lastFlowSampleAt = Date()

            if gap.gapUp > 0 || gap.gapDown > 0 {
                let now = Date()
                let minKey = Database.MinuteLocKey(ts: TimeBucket.startOfMinute(now), locationId: self.currentLocation.locationId)
                let hrKey = Database.HourLocKey(hourTs: TimeBucket.startOfHour(now), locationId: self.currentLocation.locationId)
                let b = TrafficBucket(totalUp: gap.gapUp, totalDown: gap.gapDown)
                self.pendingMinutes[minKey, default: TrafficBucket()].add(b)
                self.pendingHours[hrKey, default: TrafficBucket()].add(b)
            }
            self.flushLocked()

            let now = Date()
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

            self.scheduleTimersLocked()
            self.emitSnapshotLocked(totalUpRate: 0, totalDownRate: 0, isIdle: false, didFlush: true)
        }
    }

    func updateSettings(_ newSettings: AppSettingsData) {
        queue.async { [weak self] in
            guard let self else { return }
            let intervalChanged = self.settings.interfaceSampleSeconds != newSettings.interfaceSampleSeconds
            self.settings = newSettings
            self.customRules = newSettings.parsedCustomRules
            if intervalChanged {
                self.scheduleTimersLocked()
            }
        }
    }

    func flushPendingAsync(completion: (@MainActor @Sendable () -> Void)? = nil) {
        queue.async { [weak self] in
            guard let self else {
                if let completion { DispatchQueue.main.async { completion() } }
                return
            }
            let ifRes = self.interfaceSampler.sample()
            self.recordInterfaceDeltaLocked(ifRes)
            self.flushLocked()
            if let completion {
                DispatchQueue.main.async { completion() }
            }
        }
    }

    func flushForSignalExitOnBackground() {
        queue.sync {
            let ifRes = self.interfaceSampler.sample()
            self.recordInterfaceDeltaLocked(ifRes)
            self.eventDetector.finalizeIfNeeded(db: self.db)
            self.flushLocked()
        }
    }

    func resetAllDataAsync(completion: (@MainActor @Sendable () -> Void)? = nil) {
        queue.async { [weak self] in
            guard let self else { return }
            self.pendingMinutes.removeAll()
            self.pendingHours.removeAll()
            self.pendingProcHours.removeAll()
            self.pendingProxyAttrHours.removeAll()
            self.pendingDestHours.removeAll()
            self.recentProxyClientSlices.removeAll()
            self.latestOngoingEvent = nil
            self.windowIfUpBudget = 0
            self.windowIfDownBudget = 0
            self.sinceDate = Date()
            self.db.resetAllTrafficData(
                currentBootTime: self.interfaceSampler.bootTime,
                currentIfLast: self.interfaceSampler.ifLastDictionary
            )
            self.emitSnapshotLocked(totalUpRate: 0, totalDownRate: 0, isIdle: false, didFlush: true)
            if let completion {
                DispatchQueue.main.async { completion() }
            }
        }
    }

    // MARK: - Timers & Tick

    private func scheduleTimersLocked() {
        interfaceTimer?.cancel()
        flushTimer?.cancel()

        let sec = max(1, min(2, settings.interfaceSampleSeconds))
        let t1 = DispatchSource.makeTimerSource(queue: queue)
        t1.schedule(deadline: .now() + .seconds(sec), repeating: .seconds(sec), leeway: .milliseconds(100))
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
                self.flushLocked()
                if Date().timeIntervalSince(self.lastPruneAt) > 3600 {
                    self.lastPruneAt = Date()
                    self.db.pruneOldRecords()
                }
                let idle = IdleDetector.shared.isUserIdle(thresholdSeconds: self.settings.idleThresholdSeconds)
                self.emitSnapshotLocked(
                    totalUpRate: self.rateRing.last?.totalUpRate ?? 0,
                    totalDownRate: self.rateRing.last?.totalDownRate ?? 0,
                    isIdle: idle,
                    didFlush: true
                )
            }
        }
        t2.resume()
        flushTimer = t2
    }

    private func tickLocked() {
        let ifRes = interfaceSampler.sample()
        recordInterfaceDeltaLocked(ifRes)

        let isIdle = IdleDetector.shared.isUserIdle(thresholdSeconds: settings.idleThresholdSeconds)
        let elapsedFlow = ifRes.now.timeIntervalSince(lastFlowSampleAt)
        let targetFlowInterval: TimeInterval
        switch settings.flowRefreshMode {
        case .adaptive:
            let activeBytes = ifRes.deltaUp &+ ifRes.deltaDown
            targetFlowInterval = activeBytes >= 2_048 ? 2.0 : 5.0
        case .fast3s, .standard5s, .eco10s:
            targetFlowInterval = settings.flowRefreshMode.baseInterval
        }

        if !isFlowSampling && elapsedFlow >= (targetFlowInterval - 0.15) {
            isFlowSampling = true
            var flowRes = flowSampler.sample(
                customRules: customRules,
                maxNewConnUpBudget: windowIfUpBudget,
                maxNewConnDownBudget: windowIfDownBudget
            )
            clampFlowToInterfaceBudget(&flowRes, budgetUp: windowIfUpBudget, budgetDown: windowIfDownBudget)
            windowIfUpBudget = 0
            windowIfDownBudget = 0

            lastFlowSampleAt = flowRes.now
            let safeDt = max(0.25, flowRes.dt)
            cachedLiveProxyRates = flowRes.proxyClientDeltas.values.map { item in
                let disp = AppResolver.shared.displayName(for: item.process, bundleId: item.bundleId, path: item.path)
                return LiveProcessRateItem(
                    process: item.process,
                    displayName: disp,
                    bundleId: item.bundleId,
                    path: item.path,
                    upRate: Double(item.upBytes) / safeDt,
                    downRate: Double(item.downBytes) / safeDt,
                    isProxied: true
                )
            }
            let (eventApps, eventDests) = recordFlowDeltaLocked(flowRes, isIdle: isIdle)

            let effectiveWanRate = min(latestWanUpRate, max(ifRes.totalUpRate, latestWanUpRate))
            let prevOngoing = latestOngoingEvent
            latestOngoingEvent = eventDetector.processSample(
                now: flowRes.now,
                locationId: currentLocation.locationId,
                wanUpRateBps: effectiveWanRate,
                wanUpDeltaBytes: flowRes.wanUpDelta,
                isIdle: isIdle,
                thresholdMbps: settings.eventThresholdMbps,
                minDurationSeconds: settings.eventMinDurationSeconds,
                appSlices: eventApps,
                destSlices: eventDests,
                db: db
            )
            isFlowSampling = false
            // 若新产生了确认事件或事件刚刚结束，触发一次刷库通知使「事件」徽标实时更新
            if (prevOngoing == nil && latestOngoingEvent != nil) || (prevOngoing != nil && latestOngoingEvent == nil) {
                flushLocked()
                emitSnapshotLocked(totalUpRate: ifRes.totalUpRate, totalDownRate: ifRes.totalDownRate, isIdle: isIdle, didFlush: true)
                return
            }
        }

        if ifRes.now.timeIntervalSince(lastNetworkCheckAt) >= 20.0 {
            cachedNetwork = NetworkInfoReader.current()
            let det = LocationDetector.detectCurrent()
            if det.locationId != "loc_offline" {
                currentLocation = db.registerOrTouchLocation(det)
            }
            lastNetworkCheckAt = ifRes.now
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

    private func recordInterfaceDeltaLocked(_ res: InterfaceSampleResult) {
        guard res.deltaUp > 0 || res.deltaDown > 0 else { return }
        windowIfUpBudget &+= res.deltaUp
        windowIfDownBudget &+= res.deltaDown

        let locId = currentLocation.locationId
        let minKey = Database.MinuteLocKey(ts: TimeBucket.startOfMinute(res.now), locationId: locId)
        let hrKey = Database.HourLocKey(hourTs: TimeBucket.startOfHour(res.now), locationId: locId)
        let b = TrafficBucket(totalUp: res.deltaUp, totalDown: res.deltaDown)
        pendingMinutes[minKey, default: TrafficBucket()].add(b)
        pendingHours[hrKey, default: TrafficBucket()].add(b)
    }

    private func recordFlowDeltaLocked(
        _ res: FlowSampleOutput,
        isIdle: Bool
    ) -> (eventApps: [UploadEventAppSlice], eventDests: [UploadEventDestSlice]) {
        cachedConnections = res.activeConnections
        if res.nettopAvailable {
            latestWanUpRate = Double(res.wanUpDelta) / res.dt
            latestWanDownRate = Double(res.wanDownDelta) / res.dt
            latestLanUpRate = Double(res.lanUpDelta) / res.dt
            latestLanDownRate = Double(res.lanDownDelta) / res.dt
        } else {
            latestWanUpRate = 0
            latestWanDownRate = 0
            latestLanUpRate = 0
            latestLanDownRate = 0
        }

        if !res.proxyClientDeltas.isEmpty {
            recentProxyClientSlices.append((res.now, res.proxyClientDeltas))
        }
        recentProxyClientSlices.removeAll { res.now.timeIntervalSince($0.ts) > 10.0 }

        let hasDelta = res.wanUpDelta > 0 || res.wanDownDelta > 0 || res.lanUpDelta > 0 || res.lanDownDelta > 0
        guard hasDelta else { return ([], []) }

        let locId = currentLocation.locationId
        let minKey = Database.MinuteLocKey(ts: TimeBucket.startOfMinute(res.now), locationId: locId)
        let hrKey = Database.HourLocKey(hourTs: TimeBucket.startOfHour(res.now), locationId: locId)
        let idleWanUp = isIdle ? res.wanUpDelta : 0

        let b = TrafficBucket(
            wanUp: res.wanUpDelta,
            wanDown: res.wanDownDelta,
            lanUp: res.lanUpDelta,
            lanDown: res.lanDownDelta,
            totalUp: 0,
            totalDown: 0,
            idleWanUp: idleWanUp
        )
        pendingMinutes[minKey, default: TrafficBucket()].add(b)
        pendingHours[hrKey, default: TrafficBucket()].add(b)

        if var curMin = pendingMinutes[minKey] {
            if curMin.totalUp < curMin.wanUp &+ curMin.lanUp { curMin.totalUp = curMin.wanUp &+ curMin.lanUp }
            if curMin.totalDown < curMin.wanDown &+ curMin.lanDown { curMin.totalDown = curMin.wanDown &+ curMin.lanDown }
            pendingMinutes[minKey] = curMin
        }
        if var curHr = pendingHours[hrKey] {
            if curHr.totalUp < curHr.wanUp &+ curHr.lanUp { curHr.totalUp = curHr.wanUp &+ curHr.lanUp }
            if curHr.totalDown < curHr.wanDown &+ curHr.lanDown { curHr.totalDown = curHr.wanDown &+ curHr.lanDown }
            pendingHours[hrKey] = curHr
        }

        var eventApps: [UploadEventAppSlice] = []
        var procMap = pendingProcHours[hrKey] ?? [:]

        for (proc, rec) in res.processRecords where (rec.wanUp > 0 || rec.wanDown > 0 || rec.lanUp > 0 || rec.lanDown > 0) {
            var cur = procMap[proc] ?? Database.ProcessDeltaRecord(
                process: proc,
                bundleId: rec.bundleId,
                path: rec.path
            )
            if cur.bundleId.isEmpty && !rec.bundleId.isEmpty { cur.bundleId = rec.bundleId }
            if cur.path.isEmpty && !rec.path.isEmpty { cur.path = rec.path }
            cur.wanUp &+= rec.wanUp
            cur.wanDown &+= rec.wanDown
            cur.lanUp &+= rec.lanUp
            cur.lanDown &+= rec.lanDown
            if isIdle { cur.idleWanUp &+= rec.wanUp }
            procMap[proc] = cur

            if ProxyDetector.isProxyCore(proc) && (rec.wanUp > 0 || rec.wanDown > 0) {
                let attributedSlices = attributeProxyTrafficLocked(
                    hrKey: hrKey,
                    proxyProcess: proc,
                    proxyWanUp: rec.wanUp,
                    proxyWanDown: rec.wanDown,
                    isIdle: isIdle,
                    immediateClients: res.proxyClientDeltas
                )
                eventApps.append(contentsOf: attributedSlices)
            } else if rec.wanUp > 0 {
                let disp = AppResolver.shared.displayName(for: proc, bundleId: rec.bundleId, path: rec.path)
                eventApps.append(UploadEventAppSlice(
                    process: proc,
                    displayName: disp,
                    bundleId: rec.bundleId,
                    path: rec.path,
                    bytes: rec.wanUp,
                    isProxied: false
                ))
            }
        }
        pendingProcHours[hrKey] = procMap

        // A4: 记录公网远端去向（直连解析注册域名或 /24；代理流量若客户端 utun 暴露了真实非 Fake-IP 公网目标则解析域名，否则标记「经代理，真实去向不可见」）
        let nowTs = Int(res.now.timeIntervalSince1970)
        var destMap = pendingDestHours[hrKey] ?? [:]
        var eventDests: [UploadEventDestSlice] = []

        for d in res.wanDestinationDeltas where (d.wanUp > 0 || d.wanDown > 0) {
            let ptr = ReverseDNSResolver.shared.cachedHostname(for: d.remoteIP, enabled: settings.reverseDNSEnabled)
            let norm = DestinationAnalyzer.normalizeDestination(remoteIP: d.remoteIP, ptrHost: ptr)

            if d.isProxyCore {
                // 将代理服务器上的流量关联到当前活跃客户端进程，若客户端有真实非 Fake-IP 去向则优先展示
                let activeClients = !res.proxyClientDeltas.isEmpty
                    ? res.proxyClientDeltas
                    : (recentProxyClientSlices.last?.clients ?? [:])
                let clientSumUp = activeClients.values.reduce(UInt64(0)) { $0 &+ $1.upBytes }
                if clientSumUp > 0 && d.wanUp > 0 {
                    for (_, cli) in activeClients where cli.upBytes > 0 {
                        let shareUp = UInt64(Double(d.wanUp) * Double(cli.upBytes) / Double(clientSumUp))
                        let shareDown = UInt64(Double(d.wanDown) * Double(cli.upBytes) / Double(clientSumUp))
                        guard shareUp > 0 || shareDown > 0 else { continue }
                        let (effDest, effSvc, effProxied): (String, String, Bool)
                        if !cli.remoteHintIP.isEmpty {
                            let cPtr = ReverseDNSResolver.shared.cachedHostname(for: cli.remoteHintIP, enabled: settings.reverseDNSEnabled)
                            let cNorm = DestinationAnalyzer.normalizeDestination(remoteIP: cli.remoteHintIP, ptrHost: cPtr)
                            effDest = cNorm.destKey
                            effSvc = cNorm.serviceName
                            effProxied = cPtr == nil && cNorm.serviceName.isEmpty
                        } else {
                            effDest = "\(norm.destKey) (代理节点)"
                            effSvc = norm.serviceName
                            effProxied = true
                        }
                        let mapKey = "\(effDest)|\(cli.process)"
                        var curD = destMap[mapKey] ?? Database.DestinationDeltaRecord(
                            destKey: effDest,
                            serviceName: effSvc,
                            isProxied: effProxied,
                            appProcess: cli.process,
                            bundleId: cli.bundleId,
                            seenTs: nowTs
                        )
                        curD.wanUp &+= shareUp
                        curD.wanDown &+= shareDown
                        curD.seenTs = nowTs
                        destMap[mapKey] = curD

                        if shareUp > 0 {
                            eventDests.append(UploadEventDestSlice(destKey: effDest, serviceName: effSvc, bytes: shareUp, isProxied: effProxied))
                        }
                    }
                } else {
                    let proxyDest = "\(norm.destKey) (代理节点)"
                    let mapKey = "\(proxyDest)|\(d.process)"
                    var curD = destMap[mapKey] ?? Database.DestinationDeltaRecord(
                        destKey: proxyDest,
                        serviceName: norm.serviceName,
                        isProxied: true,
                        appProcess: d.process,
                        bundleId: d.bundleId,
                        seenTs: nowTs
                    )
                    curD.wanUp &+= d.wanUp
                    curD.wanDown &+= d.wanDown
                    curD.seenTs = nowTs
                    destMap[mapKey] = curD
                    if d.wanUp > 0 {
                        eventDests.append(UploadEventDestSlice(destKey: proxyDest, serviceName: norm.serviceName, bytes: d.wanUp, isProxied: true))
                    }
                }
            } else {
                let mapKey = "\(norm.destKey)|\(d.process)"
                var curD = destMap[mapKey] ?? Database.DestinationDeltaRecord(
                    destKey: norm.destKey,
                    serviceName: norm.serviceName,
                    isProxied: false,
                    appProcess: d.process,
                    bundleId: d.bundleId,
                    seenTs: nowTs
                )
                curD.wanUp &+= d.wanUp
                curD.wanDown &+= d.wanDown
                curD.seenTs = nowTs
                destMap[mapKey] = curD
                if d.wanUp > 0 {
                    eventDests.append(UploadEventDestSlice(destKey: norm.destKey, serviceName: norm.serviceName, bytes: d.wanUp, isProxied: false))
                }
            }
        }
        pendingDestHours[hrKey] = destMap

        return (eventApps, eventDests)
    }

    private func attributeProxyTrafficLocked(
        hrKey: Database.HourLocKey,
        proxyProcess: String,
        proxyWanUp: UInt64,
        proxyWanDown: UInt64,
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

        func distribute(totalProxyBytes: UInt64, isUpload: Bool) {
            guard totalProxyBytes > 0 else { return }
            let immSum = immediateClients.values.reduce(UInt64(0)) { $0 &+ (isUpload ? $1.upBytes : $1.downBytes) }
            let sourceMap = immSum > 0 ? immediateClients : rollingClients
            let weightSum = sourceMap.values.reduce(UInt64(0)) { $0 &+ (isUpload ? $1.upBytes : $1.downBytes) }

            if weightSum > 0 {
                let sortedApps = sourceMap.values.sorted {
                    (isUpload ? $0.upBytes : $0.downBytes) > (isUpload ? $1.upBytes : $1.downBytes)
                }
                var allocated: UInt64 = 0
                for (idx, client) in sortedApps.enumerated() {
                    let w = isUpload ? client.upBytes : client.downBytes
                    guard w > 0 else { continue }
                    let share: UInt64
                    if idx == sortedApps.count - 1 || sortedApps.dropFirst(idx + 1).allSatisfy({ (isUpload ? $0.upBytes : $0.downBytes) == 0 }) {
                        share = totalProxyBytes > allocated ? (totalProxyBytes - allocated) : 0
                    } else {
                        share = UInt64((Double(totalProxyBytes) * Double(w)) / Double(weightSum))
                    }
                    allocated &+= share
                    guard share > 0 else { continue }
                    let key = "\(proxyProcess)|\(client.process)"
                    var rec = attrMap[key] ?? Database.ProxyAttributionRecord(
                        proxyProcess: proxyProcess,
                        appProcess: client.process,
                        bundleId: client.bundleId,
                        path: client.path
                    )
                    if rec.bundleId.isEmpty && !client.bundleId.isEmpty { rec.bundleId = client.bundleId }
                    if rec.path.isEmpty && !client.path.isEmpty { rec.path = client.path }
                    if isUpload {
                        rec.estWanUp &+= share
                        if isIdle { rec.estIdleWanUp &+= share }
                        let disp = AppResolver.shared.displayName(for: client.process, bundleId: client.bundleId, path: client.path)
                        eventSlices.append(UploadEventAppSlice(
                            process: client.process,
                            displayName: disp,
                            bundleId: client.bundleId,
                            path: client.path,
                            bytes: share,
                            isProxied: true
                        ))
                    } else {
                        rec.estWanDown &+= share
                    }
                    attrMap[key] = rec
                }
            } else {
                let selfProc = "__proxy_direct__"
                let key = "\(proxyProcess)|\(selfProc)"
                var rec = attrMap[key] ?? Database.ProxyAttributionRecord(
                    proxyProcess: proxyProcess,
                    appProcess: selfProc,
                    bundleId: "",
                    path: ""
                )
                if isUpload {
                    rec.estWanUp &+= totalProxyBytes
                    if isIdle { rec.estIdleWanUp &+= totalProxyBytes }
                    let disp = AppResolver.shared.displayName(for: proxyProcess)
                    eventSlices.append(UploadEventAppSlice(
                        process: proxyProcess,
                        displayName: disp,
                        bundleId: "",
                        path: "",
                        bytes: totalProxyBytes,
                        isProxied: true
                    ))
                } else {
                    rec.estWanDown &+= totalProxyBytes
                }
                attrMap[key] = rec
            }
        }

        distribute(totalProxyBytes: proxyWanUp, isUpload: true)
        distribute(totalProxyBytes: proxyWanDown, isUpload: false)
        pendingProxyAttrHours[hrKey] = attrMap
        return eventSlices
    }

    private func flushLocked() {
        db.flushBatch(
            minutes: pendingMinutes,
            hours: pendingHours,
            procHours: pendingProcHours,
            proxyAttrHours: pendingProxyAttrHours,
            destHours: pendingDestHours,
            bootTime: interfaceSampler.bootTime,
            ifLast: interfaceSampler.ifLastDictionary
        )
        pendingMinutes.removeAll(keepingCapacity: true)
        pendingHours.removeAll(keepingCapacity: true)
        pendingProcHours.removeAll(keepingCapacity: true)
        pendingProxyAttrHours.removeAll(keepingCapacity: true)
        pendingDestHours.removeAll(keepingCapacity: true)
    }

    private func emitSnapshotLocked(totalUpRate: Double, totalDownRate: Double, isIdle: Bool, didFlush: Bool) {
        let now = Date()
        let dayStart = TimeBucket.startOfDay(now)
        let dayEnd = TimeBucket.endOfDay(now)

        var pendingTodayByLoc: [String: TrafficBucket] = [:]
        for (k, b) in pendingHours where k.hourTs >= dayStart && k.hourTs < dayEnd {
            pendingTodayByLoc[k.locationId, default: TrafficBucket()].add(b)
        }

        var pendingProcsByLoc: [String: [String: Database.ProcessDeltaRecord]] = [:]
        for (k, pMap) in pendingProcHours where k.hourTs >= dayStart && k.hourTs < dayEnd {
            var locMap = pendingProcsByLoc[k.locationId] ?? [:]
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
            pendingProcsByLoc[k.locationId] = locMap
        }

        var pendingAttrsByLoc: [String: [String: Database.ProxyAttributionRecord]] = [:]
        for (k, aMap) in pendingProxyAttrHours where k.hourTs >= dayStart && k.hourTs < dayEnd {
            var locMap = pendingAttrsByLoc[k.locationId] ?? [:]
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
            pendingAttrsByLoc[k.locationId] = locMap
        }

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
            rateHistory: rateRing,
            pendingTodayByLoc: pendingTodayByLoc,
            pendingTodayProcsByLoc: pendingProcsByLoc,
            pendingTodayProxyAttrsByLoc: pendingAttrsByLoc,
            ongoingEvent: latestOngoingEvent,
            activeConnections: cachedConnections,
            liveProxiedClientRates: cachedLiveProxyRates,
            discoveredProxyPorts: flowSampler.currentProxyPorts,
            nettopAvailable: flowSampler.nettopAvailable,
            networkSummary: cachedNetwork,
            cumulative64: interfaceSampler.cumulative64,
            bootTime: interfaceSampler.bootTime,
            sinceDate: sinceDate
        )
        onSnapshot?(snap, didFlush)
    }
}
