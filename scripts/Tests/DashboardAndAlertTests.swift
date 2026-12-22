import Foundation
import SQLite3

@MainActor
enum DashboardAndAlertTests {
    static func run() async {
        await collectorAndDashboard()
        await alerts()
    }

    private static func interface(_ up: UInt64, down: UInt64 = 0) -> InterfaceSampleResult {
        InterfaceSampleResult(now: Date(), deltaUp: up, deltaDown: down, totalUpRate: Double(up),
                              totalDownRate: Double(down), cumulative64: [:], bootTime: 1000)
    }

    private static func flow(_ connections: [ActiveConnection], available: Bool = true, waiting: Bool = false,
                             at date: Date = Date()) -> FlowSampleOutput {
        FlowSampleOutput(now: date, dt: 1, nettopAvailable: available, wanUpDelta: 0, wanDownDelta: 0,
                         lanUpDelta: 0, lanDownDelta: 0, processRecords: [:], proxyClientDeltas: [:],
                         wanDestinationDeltas: [], activeConnections: connections, waitingForFrame: waiting)
    }

    private static func drainMain() async {
        await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
    }

    private static func waitFor(_ label: String, until ready: () -> Bool) async {
        for _ in 0..<500 {
            if ready() { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        expect(false, "Timed out waiting for \(label)")
    }

    private static func flush(_ collector: TrafficCollector) async {
        await withCheckedContinuation { done in collector.flushPendingAsync { done.resume() } }
    }

    private static func collectorAndDashboard() async {
        let url = testDatabaseURL("collector")
        let db = Database(customURL: url)
        var settings = AppSettingsData()
        settings.selectedLocationFilterKey = LocationFilterSelection.allLocations.storageKey
        settings.alertsEnabled = true
        db.saveSettings(settings)
        let state = AppState(db: db)
        let collector = state.collector
        await waitFor("initial dashboard") { state.dbFlushGeneration > 0 }
        let points = (0..<24).map { i in
            RatePoint(timestampMs: i, date: Date(), totalUpRate: Double(i), totalDownRate: 0,
                      wanUpRate: Double(i), wanDownRate: 0, lanUpRate: 0, lanDownRate: 0)
        }
        state.settings.menuBarMode = .graphAndDualLine
        collector.replaySample(history: points)
        await drainMain()
        expect(state.menuRateHistory == Array(points.suffix(11)), "hidden spectrum receives the most recent bars")
        state.settings.menuBarMode = .dualLine
        expect(collector.replaySample().rateHistory.isEmpty, "hidden text mode needs no chart data")
        state.settings.menuBarMode = .graphAndDualLine
        collector.replaySample(history: [points[2]])
        await drainMain()
        expect(state.menuRateHistory == [points[2]], "updates after repeated mode switches")

        collector.setUIVisible(true)
        let active = flow([LiveProcessRateTests.connection("Client", 20)])
        let full = collector.replaySample(flow: active, history: points)
        expect(full.rateHistory == points, "visible dashboard gets full history")
        expect(full.activeConnections.count == 1 && full.processRates.ranked.count == 1, "seed active frame")
        let waiting = collector.replaySample(flow: flow([], waiting: true))
        expect(waiting.activeConnections.count == 1 && waiting.lastConnectionSampleAt == active.now, "preserve while waiting")
        let closed = collector.replaySample(flow: flow([]))
        expect(closed.activeConnections.isEmpty && closed.processRates.ranked.isEmpty, "clear after a successful empty frame")
        collector.replaySample(flow: active)
        let failed = collector.replaySample(flow: flow([], available: false))
        expect(!failed.nettopAvailable && failed.activeConnections.isEmpty && failed.lastConnectionSampleAt == active.now,
               "a failure retains only the last valid sample time")
        let old = collector.replaySample(flow: flow(active.activeConnections, at: Date().addingTimeInterval(-31)))
        expect(old.activeConnections.isEmpty && old.processRates.ranked.isEmpty, "expire stalled traffic")

        // 菜单切换会异步保存设置。通过同一写队列读回设置后，再从第二个连接安装回滚触发器。
        expect(db.loadSettings().menuBarMode == .graphAndDualLine, "persist the most recent menu mode")
        var handle: OpaquePointer?
        guard sqlite3_open(url.path, &handle) == SQLITE_OK, let sql = handle else {
            if let handle { sqlite3_close(handle) }
            expect(false, "open second connection")
            return
        }
        defer { sqlite3_close(sql) }
        sqlite3_busy_timeout(sql, 3_000)
        func executeFixture(_ statement: String, _ label: String) -> Bool {
            let result = sqlite3_exec(sql, statement, nil, nil, nil)
            expect(result == SQLITE_OK, "\(label) (\(result)): \(String(cString: sqlite3_errmsg(sql)))")
            return result == SQLITE_OK
        }
        let failInsert = "CREATE TRIGGER abort_batch BEFORE INSERT ON totals_hour BEGIN SELECT RAISE(ABORT, 'failed batch'); END;"
        guard executeFixture(failInsert, "install rollback fixture") else { return }
        collector.replaySample(interface: interface(10_000_000))
        await flush(collector)
        let dayStart = TimeBucket.startOfDay()
        let dayEnd = TimeBucket.endOfDay()
        func stored() -> UInt64 { db.queryTotalsRaw(from: dayStart, to: dayEnd, locationFilter: .allLocations).totalUp }
        var generation = state.dbFlushGeneration
        state.refreshAggregatedStatsAsync()
        await waitFor("failed flush") { state.dbFlushGeneration > generation }
        expect(stored() == 0 && state.todayBucket.totalUp == 10_000_000, "failed flush keeps the pending batch once")
        guard executeFixture("DROP TRIGGER abort_batch;", "allow retry") else { return }
        generation = state.dbFlushGeneration
        await flush(collector)
        await waitFor("retry flush") { state.dbFlushGeneration > generation }
        expect(stored() == 10_000_000 && state.todayBucket.totalUp == stored(), "successful retry must not double totals")
        collector.replaySample(interface: interface(2_000_000))
        state.refreshAggregatedStatsAsync()
        collector.flushPendingAsync()
        collector.replaySample(interface: interface(3_000_000))
        await drainMain()
        await waitFor("concurrent flush") { state.todayBucket.totalUp == 15_000_000 }
        expect(stored() == 12_000_000 && state.todayBucket.totalUp == 15_000_000, "include only post-commit increments")
        expect(state.todayHourlyPoints.reduce(0) { $0 + $1.bucket.totalUp } == 15_000_000, "hourly rows match the dashboard")
    }

    @MainActor
    private final class Notifications {
        var ids: [String] = []
        var quotaCallbacks: [@MainActor @Sendable (Bool) -> Void] = []
        var submit: AlertManager.NotificationSubmission {
            { [self] id, _, _, reply in
                ids.append(id)
                if id.hasPrefix("netmeter.day_wan_") || id.hasPrefix("netmeter.cycle_wan_") {
                    if let reply { quotaCallbacks.append(reply) }
                } else {
                    reply?(true)
                }
            }
        }
        func count(_ prefix: String) -> Int { ids.filter { $0.hasPrefix("netmeter.\(prefix)") }.count }
        func finish(_ accepted: Bool) {
            guard !quotaCallbacks.isEmpty else {
                expect(false, "missing notification callback")
                return
            }
            quotaCallbacks.removeFirst()(accepted)
        }
    }

    private static func alerts() async {
        let db = testDatabase("alerts")
        var settings = AppSettingsData()
        settings.alertsEnabled = false
        settings.alertIdleSummaryEnabled = false
        settings.alertLargeTransferDoneEnabled = false
        settings.alertAIRouteDriftEnabled = false
        settings.alertNewPublicWifiEnabled = false
        settings.alertNetworkRecoveryEnabled = false
        settings.hotspotGuardEnabled = true
        settings.alertNewProcessHeavyTrafficEnabled = true
        db.saveSettings(settings)
        let key = Database.HourLocKey(hourTs: TimeBucket.startOfDay() - 3600, locationId: "other-network")
        let old = Database.ProcessDeltaRecord(process: "Known", bundleId: "known.app", path: "", wanDown: 500)
        let previous = Database.ProxyAttributionRecord(proxyProcess: "mihomo", appProcess: "KnownProxy",
            bundleId: "", path: "", estWanDown: 500)
        expect(db.flushBatch(minutes: [:], hours: [:], procHours: [key: ["Known": old]],
                             proxyAttrHours: [key: ["proxy": previous]], bootTime: 1000, ifLast: [:]),
               "install history on a different network")
        let state = AppState(db: db)
        let collector = state.collector
        await waitFor("alert history") { state.dbFlushGeneration > 0 }
        let late = Database.ProcessDeltaRecord(process: "Late", bundleId: "", path: "", wanDown: 1200)
        expect(db.flushBatch(minutes: [:], hours: [:], procHours: [key: ["Late": late]], bootTime: 1000, ifLast: [:]),
               "commit a late record for yesterday")
        let generation = state.dbFlushGeneration
        state.refreshAggregatedStatsAsync()
        await waitFor("late historical sample") { state.dbFlushGeneration > generation }
        guard state.networkControl.ssidRules.isEmpty, !state.aiGuard.isShieldEnabled else {
            expect(false, "Fixture must have isolated preferences")
            return
        }
        let sent = Notifications()
        let manager = AlertManager(appState: state, submitNotification: sent.submit)
        let phone = NetworkLocationRecord(locationId: "test-phone", name: "手机热点", ssid: "Test-iPhone",
            gatewayMAC: "", interfaceName: "en0", includeInISP: false, createdTs: 0, lastSeenTs: 0)
        state.isUploadAlertActive = true
        collector.replaySample(location: phone)
        var delayed = interface(300_000_000)
        delayed.startupGap.obytes = 300_000_000
        let snapshot = collector.replaySample(interface: delayed)
        await drainMain()
        expect(state.currentSessionUpBytes == 0 && sent.count("hotspot_cap_") == 0,
               "a delayed restart gap cannot trigger this session's hotspot threshold")
        expect(snapshot.sampledTraffic?.obytes == 0, "delayed gap stays out of current session")
        collector.replaySample(interface: interface(60_000_000, down: 140_000_000))
        await drainMain()
        expect(!state.isDashboardVisible && !state.isPopoverVisible && state.isHotspotActive, "hidden dashboard fixture")
        expect(state.currentSessionUpBytes == 60_000_000 && state.currentSessionDownBytes == 140_000_000,
               "current usage independent of published UI")
        expect(sent.count("hotspot_cap_") == 1, "notify on the exact threshold frame")
        expect(!state.isUploadAlertActive, "clear high upload status while disabled")
        collector.replaySample(interface: interface(50_000))
        await drainMain()
        expect(sent.count("hotspot_cap_") == 1, "debounce subsequent over-limit frames")
        state.resetCurrentSessionMeter()
        collector.replaySample(interface: interface(125))
        await drainMain()
        expect(state.currentSessionUpBytes == 125 && state.currentSessionDownBytes == 0, "reset session baseline")
        let firstSession = state.sessionID
        let another = NetworkLocationRecord(locationId: "test-phone-b", name: "手机热点 B", ssid: "Other-iPhone",
            gatewayMAC: "", interfaceName: "en0", includeInISP: false, createdTs: 0, lastSeenTs: 0)
        collector.replaySample(location: another)
        collector.replaySample(interface: interface(200_000_000))
        await drainMain()
        expect(state.sessionID != firstSession && state.currentSessionUpBytes == 200_000_000, "separate rapid network changes")
        expect(sent.count("hotspot_cap_") == 2, "each independent hotspot session can alert in the same second")

        let noon = Calendar.current.startOfDay(for: Date()).addingTimeInterval(12 * 3600)
        state.settings.dailySummaryNotificationEnabled = true
        state.settings.weeklySummaryNotificationEnabled = true
        manager.evaluate(wanUpRate: 0, today: nil, cycle: nil, now: noon)
        await waitFor("independent digests") { sent.count("daily.") == 1 && sent.count("weekly.") == 1 }
        expect(sent.count("daily.") == 1 && sent.count("weekly.") == 1, "independent digests during quota rollover")
        state.settings.dailySummaryNotificationEnabled = false
        state.settings.weeklySummaryNotificationEnabled = false

        let hidden = collector.replaySample(flow: flow([LiveProcessRateTests.connection("Uploader", 1_000_000, bundle: "app.new")]))
        await drainMain()
        expect(hidden.activeConnections.isEmpty && hidden.processRates.heavyTransfers.count == 1,
               "hidden snapshot supplies candidates without socket details")
        expect(sent.count("new_proc_heavy_") == 1, "direct rate at threshold with different process and display names")
        collector.replaySample(flow: flow([LiveProcessRateTests.connection("OtherHelper", 3_000_000, bundle: "APP.NEW")]))
        collector.replaySample(flow: flow([LiveProcessRateTests.connection("KnownHelper", 0, 6_000_000, bundle: "KNOWN.APP")]))
        collector.replaySample(flow: flow([LiveProcessRateTests.connection("KnownProxy", 0, 6_000_000)]))
        collector.replaySample(flow: flow([LiveProcessRateTests.connection("Late", 0, 6_000_000)]))
        collector.replaySample(flow: flow([LiveProcessRateTests.connection("Below", 999_999, 4_999_999)]))
        await drainMain()
        expect(sent.count("new_proc_heavy_") == 1, "exclude duplicates, historical downloads and sub-threshold transfers")
        collector.replaySample(flow: flow([LiveProcessRateTests.connection("DownloadOnly", 0, 5_000_000)]))
        var proxied = flow([LiveProcessRateTests.connection("mihomo", 2_000_000), LiveProcessRateTests.connection("ProxyOnly", 2_000_000, viaProxy: true)])
        proxied.wanUpDelta = 2_000_000
        proxied.proxyClientDeltas["ProxyOnly"] = ProxyClientSampleDelta(process: "ProxyOnly", bundleId: "", path: "", upBytes: 2_000_000)
        collector.replaySample(flow: proxied)
        collector.replaySample(flow: flow([LiveProcessRateTests.connection("ProxyOnly", 2_000_000)]))
        await drainMain()
        expect(sent.count("new_proc_heavy_") == 3, "one download-only and one proxy notification, no repeat when direct")
        state.settings.alertNewProcessHeavyTrafficEnabled = false
        collector.replaySample(flow: flow([LiveProcessRateTests.connection("Muted", 3_000_000)]))
        await drainMain()
        expect(sent.count("new_proc_heavy_") == 3, "respect independent alert switch")
        state.settings.alertNewProcessHeavyTrafficEnabled = true
        collector.replaySample(flow: flow([LiveProcessRateTests.connection("Shared", 1_500_000, bundle: "app.one"),
                                           LiveProcessRateTests.connection("Shared", 2_000_000, bundle: "app.two")]))
        await drainMain()
        expect(sent.count("new_proc_heavy_") == 5, "independent bundle IDs in a single frame must both alert")

        // Hidden-window hotspot hog detection must work via sampledProcessRates even when activeConnections is empty.
        state.settings.hotspotGuardEnabled = true
        collector.replaySample(location: another)
        collector.replaySample(interface: interface(1_000_000))
        var hogFlow = flow([LiveProcessRateTests.connection("CloudBackup", 900_000, bundle: "com.example.backup")])
        hogFlow.wanUpDelta = 900_000
        let hogSnap = collector.replaySample(flow: hogFlow)
        await drainMain()
        expect(hogSnap.activeConnections.isEmpty && state.hotspotHogCandidate?.process == "CloudBackup",
               "hidden-window hotspot guard must detect high-rate hog via sampledProcessRates")

        state.isUploadAlertActive = true
        state.settings.hotspotGuardEnabled = false
        collector.replaySample()
        await drainMain()
        expect(!state.isUploadAlertActive, "clear a stale high upload flag even when all alert groups are off")

        state.settings.alertsEnabled = true
        state.settings.dailyWanUploadQuotaGB = 1
        func quota(_ bytes: UInt64, after: Double, on target: AlertManager) {
            target.evaluate(wanUpRate: 0, today: TrafficBucket(wanUp: bytes), cycle: TrafficBucket(),
                            now: noon.addingTimeInterval(after))
        }
        func persisted() -> Set<String> {
            _ = db.loadSettings() // wait for preceding writes
            return db.loadFiredQuotaCategories()
        }
        quota(800_000_000, after: 0, on: manager)
        quota(850_000_000, after: 1, on: manager)
        expect(sent.quotaCallbacks.count == 1 && persisted().isEmpty, "only one in flight, nothing persisted yet")
        sent.finish(false)
        quota(850_000_000, after: 15, on: manager)
        expect(sent.quotaCallbacks.isEmpty && persisted().isEmpty, "failed submission retains retry eligibility")
        quota(850_000_000, after: 61, on: manager)
        sent.finish(true)
        expect(persisted().count == 1 && persisted().first?.hasSuffix("_80") == true, "persist only after acceptance")
        let restarted = AlertManager(appState: state, submitNotification: sent.submit)
        quota(999_000_000, after: 62, on: restarted)
        expect(sent.quotaCallbacks.isEmpty, "successful notice survives a restart")
        quota(1_000_000_000, after: 63, on: restarted)
        sent.finish(true)
        expect(persisted().count == 2, "100 percent notification retains both thresholds")
        restarted.resetRuntimeState()
        expect(persisted().isEmpty, "reset clears successful keys")
        quota(1_010_000_000, after: 64, on: restarted)
        restarted.resetRuntimeState()
        sent.finish(true)
        expect(persisted().isEmpty, "late success after reset cannot resurrect old keys")
        quota(1_010_000_000, after: 65, on: restarted)
        sent.finish(true)
        expect(persisted().count == 2, "jumping directly to 100 percent also suppresses 80 percent")
    }
}
