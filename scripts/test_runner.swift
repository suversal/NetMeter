import Foundation
import SQLite3

private var passedAssertions = 0
private var failedAssertions = 0

private func expect(_ condition: @autoclosure () -> Bool, _ message: String, file: String = #fileID, line: Int = #line) {
    if condition() {
        passedAssertions += 1
    } else {
        failedAssertions += 1
        fputs("❌ ASSERTION FAILED [\(file):\(line)]: \(message)\n", stderr)
    }
}

private func runCoreRegressionSuite() {
    print("▶ Running NetMeter 3.5 Core Regression Suite...")

    // 1. 32-bit Counter Wrap vs USB/Dock NIC Reset
    let usbResetDelta = Counters.delta(5_000, 1_000_000_000, dt: 2.0)
    expect(usbResetDelta == 5_000, "NIC reset from 1.0 GB to 5 KB must yield 5_000 B, not 3.29 GB wrap (got \(usbResetDelta))")

    let genuineWrapDelta = Counters.delta(15_000_000, 4_290_000_000, dt: 2.0)
    let expectedWrap = (UInt64(UInt32.max) + 1 - 4_290_000_000) + 15_000_000
    expect(genuineWrapDelta == expectedWrap, "Genuine 32-bit wrap near 4 GiB must preserve \(expectedWrap) B (got \(genuineWrapDelta))")

    // 2. Binary CIDR / Fake-IP / Tailscale / NAT64 / Uncompressed IPv6 Loopback
    expect(LANClassifier.isLANAddress("0:0:0:0:0:0:0:1", isV6: true), "Uncompressed IPv6 loopback 0:0:0:0:0:0:0:1 must be LAN")
    expect(LANClassifier.isFakeIP("198.18.0.25", isV6: false), "198.18.0.25 must be identified as Fake-IP")
    expect(!LANClassifier.isLANAddress("198.18.0.25", isV6: false), "Fake-IPv4 must NOT be classified as LAN")
    expect(LANClassifier.isFakeIP("fdfe:dcba:9876::1", isV6: true), "fdfe:dcba::/32 must be identified as Fake-IPv6")
    expect(!LANClassifier.isLANAddress("fdfe:dcba:9876::1", isV6: true), "Fake-IPv6 must NOT be classified as LAN")
    expect(LANClassifier.isOverlayOrCGNAT("100.100.100.100", isV6: false), "Tailscale 100.64.0.0/10 must be identified as Overlay/CGNAT")
    expect(LANClassifier.isOverlayOrCGNAT("fd7a:115c:a1e0::1234", isV6: true), "Tailscale ULA fd7a:115c:a1e0::/48 must be identified as Overlay/CGNAT")
    expect(LANClassifier.isLANAddress("64:ff9b::192.168.1.10", isV6: true), "NAT64 wrapping private RFC1918 IP must be LAN")
    expect(!LANClassifier.isLANAddress("64:ff9b::8.8.8.8", isV6: true), "NAT64 wrapping public 8.8.8.8 must be WAN")

    // 3. ProxyAttributionEngine Exact Byte Conservation & Over-Budget Clamping
    let rawProcs: [AppUsageRow] = [
        AppUsageRow(process: "verge-mihomo", displayName: "verge-mihomo", bundleId: "", path: "", wanUp: 100_000_000, wanDown: 200_000_000, lanUp: 0, lanDown: 0, idleWanUp: 10_000_000),
        AppUsageRow(process: "Safari", displayName: "Safari", bundleId: "com.apple.Safari", path: "", wanUp: 20_000_000, wanDown: 50_000_000, lanUp: 0, lanDown: 0, idleWanUp: 0),
    ]
    let proxyAttrs: [ProxyAttributionRow] = [
        ProxyAttributionRow(proxyProcess: "verge-mihomo", appProcess: "Telegram", displayName: "Telegram", bundleId: "ru.keepcoder.Telegram", path: "", estWanUp: 60_000_000, estWanDown: 120_000_000, estIdleWanUp: 5_000_000),
        ProxyAttributionRow(proxyProcess: "verge-mihomo", appProcess: "Cursor", displayName: "Cursor", bundleId: "com.todesktop.cursor", path: "", estWanUp: 25_000_000, estWanDown: 40_000_000, estIdleWanUp: 0),
        ProxyAttributionRow(proxyProcess: "verge-mihomo", appProcess: "__proxy_direct__", displayName: "代理自身", bundleId: "", path: "", estWanUp: 5_000_000, estWanDown: 10_000_000, estIdleWanUp: 0),
    ]
    let merged = ProxyAttributionEngine.merge(rawProcs: rawProcs, proxyAttrs: proxyAttrs, overrides: [:])
    let totalMergedUp = merged.allActive.reduce(UInt64(0)) { $0 + $1.wanUp }
    let totalMergedDown = merged.allActive.reduce(UInt64(0)) { $0 + $1.wanDown }
    expect(totalMergedUp == 120_000_000, "ProxyAttributionEngine must conserve exact wanUp bytes (expected 120M, got \(totalMergedUp))")
    expect(totalMergedDown == 250_000_000, "ProxyAttributionEngine must conserve exact wanDown bytes (expected 250M, got \(totalMergedDown))")
    let residualRow = merged.allActive.first { $0.process == "verge-mihomo" }
    expect(residualRow?.wanUp == 15_000_000, "Proxy residual must retain __proxy_direct__ + unattributed bytes = 15M (got \(residualRow?.wanUp ?? 0))")

    // Over-budget proxy attribution clamping test
    let overAttrs: [ProxyAttributionRow] = [
        ProxyAttributionRow(proxyProcess: "verge-mihomo", appProcess: "Telegram", displayName: "Telegram", bundleId: "", path: "", estWanUp: 150_000_000, estWanDown: 0),
    ]
    let overMerged = ProxyAttributionEngine.merge(rawProcs: rawProcs, proxyAttrs: overAttrs, overrides: [:])
    let overTotalUp = overMerged.allActive.reduce(UInt64(0)) { $0 + $1.wanUp }
    expect(overTotalUp == 120_000_000, "Over-budget proxy attribution must clamp to core physical wanUp (expected 120M, got \(overTotalUp))")

    // 4. Formatter 999.5 Step-up & Month-end Billing Cycle (Day 31)
    let fmtBytesEdge = Fmt.bytes(UInt64(999_600_000))
    expect(!fmtBytesEdge.contains("1000"), "Fmt.bytes(999.6 MB) must step up to 1.00 GB instead of 1000 MB (got \(fmtBytesEdge))")
    let fmtRateEdge = Fmt.rate(999_600_000, useBits: false)
    expect(!fmtRateEdge.contains("1000"), "Fmt.rate(999.6 MB/s) must step up to 1.00 GB/s instead of 1000 MB/s (got \(fmtRateEdge))")

    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone.current
    let feb2026 = cal.date(from: DateComponents(year: 2026, month: 2, day: 15, hour: 12))!
    let cycFeb = TimeBucket.billingCycleRange(now: feb2026, startDay: 31)
    let startComps = cal.dateComponents([.year, .month, .day], from: cycFeb.start)
    let endComps = cal.dateComponents([.year, .month, .day], from: cycFeb.end)
    expect(startComps.month == 1 && startComps.day == 31, "Feb 15 with startDay=31 must start Jan 31 (got \(startComps))")
    expect(endComps.month == 2 && endComps.day == 28, "Feb 2026 with startDay=31 must align cycle end to Feb 28 (got \(endComps))")

    // 5. Offline GeoIP & CSV Formula Injection Protection
    expect(OfflineGeoIPDatabase.lookup(ipOrKey: "223.5.5.5")?.flag == "🇨🇳", "OfflineGeoIP must resolve 223.5.5.5 to CN offline")
    expect(OfflineGeoIPDatabase.lookup(ipOrKey: "8.8.8.8")?.flag == "🇺🇸", "OfflineGeoIP must resolve 8.8.8.8 to US offline")
    let csvSafe = TrafficExporter.escapeCSV("=1+1")
    expect(csvSafe == "\"'=1+1\"", "escapeCSV must neutralize '=' formula prefix (got \(csvSafe))")

    // 6. SQLite First-Run Hotspot Isolation & Atomic Transaction Rollback
    let tmpDir = URL(fileURLWithPath: NSTemporaryDirectory())
    let dbURL = tmpDir.appendingPathComponent("nm_regression_\(ProcessInfo.processInfo.processIdentifier).sqlite")
    defer {
        try? FileManager.default.removeItem(at: dbURL)
        try? FileManager.default.removeItem(atPath: dbURL.path + "-wal")
        try? FileManager.default.removeItem(atPath: dbURL.path + "-shm")
    }

    let db = Database(customURL: dbURL)
    let hotspotDet = DetectedNetworkLocation(
        locationId: "loc_hotspot_iphone",
        suggestedName: "iPhone 个人热点",
        ssid: "Sue's iPhone",
        gatewayIP: "172.20.10.1",
        gatewayMAC: "aa:bb:cc:dd:ee:01",
        interfaceName: "en0",
        isHotspotLikely: true
    )
    let hotspotRec = db.registerOrTouchLocation(hotspotDet)
    expect(hotspotRec.includeInISP == false, "First-run personal hotspot must default to includeInISP == false")

    let nowTs = 1_764_576_000 // aligned hour
    let hotBucket = TrafficBucket(wanUp: 500_000_000, wanDown: 800_000_000, lanUp: 0, lanDown: 0, totalUp: 500_000_000, totalDown: 800_000_000, idleWanUp: 0)
    let okFlush1 = db.flushBatch(
        minutes: [Database.MinuteLocKey(ts: nowTs, locationId: hotspotRec.locationId): hotBucket],
        hours: [Database.HourLocKey(hourTs: nowTs, locationId: hotspotRec.locationId): hotBucket],
        procHours: [:],
        bootTime: 1000,
        ifLast: ["en0": [800_000_000, 500_000_000]],
        lastLocationId: hotspotRec.locationId
    )
    expect(okFlush1 == true, "Normal flushBatch must succeed")

    let ispTotals = db.queryTotalsRaw(from: nowTs - 3600, to: nowTs + 7200, locationFilter: .ispCountedOnly)
    let hotspotOnlyTotals = db.queryTotalsRaw(from: nowTs - 3600, to: nowTs + 7200, locationFilter: .hotspotOnly)
    let allTotals = db.queryTotalsRaw(from: nowTs - 3600, to: nowTs + 7200, locationFilter: .allLocations)
    expect(ispTotals.wanUp == 0 && ispTotals.wanDown == 0, "First-run hotspot traffic must be 0 B in .ispCountedOnly (got \(ispTotals.wanUp))")
    expect(hotspotOnlyTotals.wanDown == 800_000_000, "Hotspot traffic must be isolated in .hotspotOnly (got \(hotspotOnlyTotals.wanDown))")
    expect(allTotals.wanUp == 500_000_000, "Hotspot traffic must still be preserved in .allLocations (got \(allTotals.wanUp))")

    // Ensure loc_unattributed_gap never hijacks subsequent real Wi-Fi registration via blank-MAC matching
    _ = db.registerOrTouchLocation(DetectedNetworkLocation(
        locationId: "loc_unattributed_gap",
        suggestedName: "停机期间网卡续算",
        ssid: "",
        gatewayIP: "",
        gatewayMAC: "",
        interfaceName: "en0",
        isHotspotLikely: true
    ))
    let realOffice = db.registerOrTouchLocation(DetectedNetworkLocation(
        locationId: "loc_office_wifi",
        suggestedName: "办公室 (Wi-Fi)",
        ssid: "OfficeNet",
        gatewayIP: "10.0.1.1",
        gatewayMAC: "aa:bb:cc:99:88:77",
        interfaceName: "en0",
        isHotspotLikely: false
    ))
    expect(realOffice.locationId == "loc_office_wifi" && !realOffice.isInternalGapBucket, "Real Wi-Fi must never merge into loc_unattributed_gap (got \(realOffice.locationId))")

    // Canonical display name deduplication across Mesh Wi-Fi dual-AP split home locations
    let homeA = db.registerOrTouchLocation(DetectedNetworkLocation(
        locationId: "loc_home_a",
        suggestedName: "家里 (Wi-Fi)",
        ssid: "HomeWiFi",
        gatewayIP: "192.168.31.1",
        gatewayMAC: "aa:bb:cc:11:22:01",
        interfaceName: "en0",
        isHotspotLikely: false
    ))
    let homeB = db.registerOrTouchLocation(DetectedNetworkLocation(
        locationId: "loc_home_b",
        suggestedName: "家里（Wi-Fi）",
        ssid: "HomeWiFi_5G",
        gatewayIP: "192.168.31.1",
        gatewayMAC: "aa:bb:cc:11:22:02",
        interfaceName: "en0",
        isHotspotLikely: false
    ))
    expect(homeA.canonicalDisplayName == homeB.canonicalDisplayName, "Full-width and half-width brackets must normalize to identical canonicalDisplayName")
    let homeBucketA = TrafficBucket(wanUp: 100_000_000, wanDown: 300_000_000, lanUp: 0, lanDown: 0, totalUp: 100_000_000, totalDown: 300_000_000, idleWanUp: 0)
    let homeBucketB = TrafficBucket(wanUp: 250_000_000, wanDown: 700_000_000, lanUp: 0, lanDown: 0, totalUp: 250_000_000, totalDown: 700_000_000, idleWanUp: 0)
    _ = db.flushBatch(
        minutes: [:],
        hours: [
            Database.HourLocKey(hourTs: nowTs, locationId: homeA.locationId): homeBucketA,
            Database.HourLocKey(hourTs: nowTs, locationId: homeB.locationId): homeBucketB,
        ],
        procHours: [:],
        bootTime: 1000,
        ifLast: ["en0": [1_800_000_000, 850_000_000]],
        lastLocationId: homeB.locationId
    )
    let mergedSingleHome = db.queryTotalsRaw(from: nowTs - 3600, to: nowTs + 7200, locationFilter: .single(homeA.locationId))
    expect(mergedSingleHome.wanUp == 350_000_000 && mergedSingleHome.wanDown == 1_000_000_000, "Selecting .single(homeA) must merge traffic across split canonical siblings (got \(mergedSingleHome.wanUp))")

    // 7. VPS Backbone Classifier, AI Guard Rules & Dual-Direction Insights
    expect(VPSBenchmarkService.classifyBackboneHopIP("59.43.187.1").isPremium == true, "59.43.* must be recognized as China Telecom CN2 GIA premium")
    expect(VPSBenchmarkService.classifyBackboneHopIP("218.105.2.1").isPremium == true, "218.105.* must be recognized as China Unicom AS9929 premium")
    expect(VPSBenchmarkService.classifyBackboneHopIP("202.97.33.1").isPremium == false, "202.97.* must be recognized as standard 163 backbone")

    for fmt in ProxyRuleClientFormat.allCases {
        let rules = AIGuardService.generateAntiBanRules(format: fmt, groupName: "AI-Fixed")
        expect(rules.contains("anthropic.com") && rules.contains("statsig.com") && rules.contains("AI-Fixed"), "AI Guard rule generator for \(fmt.rawValue) must include anthropic.com + statsig.com + group name")
    }

    let dualInsight = InsightsEngine.evaluate(
        today: TrafficBucket(wanUp: 80_000_000, wanDown: 2_400_000_000, lanUp: 0, lanDown: 0, totalUp: 80_000_000, totalDown: 2_400_000_000, idleWanUp: 0),
        todayHourly: [],
        topRealApps: [AppUsageRow(process: "Cursor", displayName: "Cursor", bundleId: "", path: "", wanUp: 50_000_000, wanDown: 1_800_000_000, lanUp: 0, lanDown: 0)],
        allTodayApps: [AppUsageRow(process: "Cursor", displayName: "Cursor", bundleId: "", path: "", wanUp: 50_000_000, wanDown: 1_800_000_000, lanUp: 0, lanDown: 0)],
        prior7DaysAvgWanUp: 60_000_000,
        prior7DaysAvgWanDown: 500_000_000,
        prior7DaysActiveDays: 5,
        prior7DaysKnownUploadApps: ["Cursor"],
        todayEventsCount: 0,
        isHotspotActive: true,
        sessionUpBytes: 40_000_000,
        sessionDownBytes: 300_000_000
    )
    expect(dualInsight.headline.contains("下载") && dualInsight.headline.contains("上传"), "InsightsEngine headline must report both download and upload (got \(dualInsight.headline))")
    expect(dualInsight.items.contains(where: { $0.title.contains("主要下载应用") }), "InsightsEngine must attribute top download app")
    expect(dualInsight.items.contains(where: { $0.title.contains("手机热点") }), "InsightsEngine must warn on active mobile hotspot consumption")

    // Inject an abort trigger on totals_hour to verify atomic ROLLBACK across samples_minute + meta
    var rawConn: OpaquePointer?
    if sqlite3_open(dbURL.path, &rawConn) == SQLITE_OK, let rawConn {
        sqlite3_exec(rawConn, """
        CREATE TRIGGER fail_totals_hour BEFORE INSERT ON totals_hour
        BEGIN
            SELECT RAISE(ABORT, 'simulated disk/schema failure');
        END;
        """, nil, nil, nil)
        sqlite3_close(rawConn)
    }

    let failTs = nowTs + 3600
    let failBucket = TrafficBucket(wanUp: 123_456_789, wanDown: 0, lanUp: 0, lanDown: 0, totalUp: 123_456_789, totalDown: 0, idleWanUp: 0)
    let okFlush2 = db.flushBatch(
        minutes: [Database.MinuteLocKey(ts: failTs, locationId: hotspotRec.locationId): failBucket],
        hours: [Database.HourLocKey(hourTs: failTs, locationId: hotspotRec.locationId): failBucket],
        procHours: [:],
        bootTime: 2000,
        ifLast: ["en0": [999_999_999, 999_999_999]],
        lastLocationId: hotspotRec.locationId
    )
    expect(okFlush2 == false, "flushBatch must return false when totals_hour insert fails")

    let rolledBackMinute = db.queryMinutesTotalsRaw(from: failTs, to: failTs + 60, locationFilter: .allLocations)
    let baselineAfterRollback = db.loadBaseline()
    expect(rolledBackMinute.wanUp == 0, "samples_minute write must be atomically rolled back on totals_hour failure (got \(rolledBackMinute.wanUp))")
    expect(baselineAfterRollback.bootTime == 1000, "meta boot_time baseline must NOT advance when transaction rolls back (got \(baselineAfterRollback.bootTime))")

    if failedAssertions == 0 {
        print("✅ All \(passedAssertions) assertions passed!")
    } else {
        fputs("❌ \(failedAssertions) assertions failed (\(passedAssertions) passed)\n", stderr)
        Darwin.exit(1)
    }
}

@main
enum NetMeterTestMain {
    static func main() {
        runCoreRegressionSuite()
    }
}
