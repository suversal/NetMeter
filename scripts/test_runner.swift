import AppKit
import Darwin
import Foundation
import SQLite3
import SwiftUI

private var passedAssertions = 0
private var failedAssertions = 0

func expect(_ condition: @autoclosure () -> Bool, _ message: String, file: String = #fileID, line: Int = #line) {
    if condition() {
        passedAssertions += 1
    } else {
        failedAssertions += 1
        fputs("❌ ASSERTION FAILED [\(file):\(line)]: \(message)\n", stderr)
    }
}

@MainActor
private func runCoreRegressionSuite() async {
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

    LiveProcessRateTests.run()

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

    // 8. Round-1 Cross-Review Regressions: 25Gbps Wrap, IPv6 /48 Canonicalization, Wildcard UDP, Surge Proxy, Orphan Clamping
    let tenGbWrapDelta = Counters.delta(800_000_000, 3_500_000_000, dt: 2.0)
    let expected10GbWrap = (UInt64(UInt32.max) + 1 - 3_500_000_000) + 800_000_000
    expect(tenGbWrapDelta == expected10GbWrap, "10GbE/25GbE 32-bit wrap (~1.6 GB in 2s = 6.4 Gbps) must be preserved (got \(tenGbWrapDelta))")

    expect(DestinationAnalyzer.aggregateSubnet("240e::1234:5678") == "240e::/48", "Compressed IPv6 /48 must canonicalize to 240e::/48 instead of 240e:1234::/48 (got \(DestinationAnalyzer.aggregateSubnet("240e::1234:5678")))")
    expect(DestinationAnalyzer.aggregateSubnet("2001:0db8:0000:0042::1") == "2001:db8::/48", "Expanded IPv6 /48 must canonicalize to 2001:db8::/48 (got \(DestinationAnalyzer.aggregateSubnet("2001:0db8:0000:0042::1")))")
    expect(CIDRRule.parse("2001:db8::abcd/48")?.raw == "2001:db8::/48", "CIDRRule.parse must mask host bits in IPv6 canonical string")

    expect(LANClassifier.isLAN(flow: "udp4 *:5353<->*:*", processName: "mDNSResponder", interfaceName: "en0"), "mDNS :5353 wildcard UDP must remain LAN")
    expect(!LANClassifier.isLAN(flow: "udp4 192.168.1.5:51413<->*:*", processName: "qbittorrent", interfaceName: "en0"), "High-port BitTorrent uTP/DHT wildcard UDP on en0 must count as WAN, not LAN")
    expect(LANClassifier.isLAN(flow: "udp4 *:51413<->*:*", processName: "qbittorrent", interfaceName: "bridge0"), "Thunderbolt Bridge (bridge0) wildcard UDP must remain LAN")

    expect(ProxyDetector.isProxyCore("Surge") && ProxyDetector.isProxyCore("Surge-Mac") && ProxyDetector.isProxyCore("com.nssurge.surge-mac.ne") && ProxyDetector.isProxyCore("Stash"), "ProxyDetector must recognize Surge & Stash cores case-insensitively")
    let orphanMerged = ProxyAttributionEngine.merge(
        rawProcs: [AppUsageRow(process: "Safari", displayName: "Safari", bundleId: "com.apple.Safari", path: "", wanUp: 10_000_000, wanDown: 20_000_000, lanUp: 0, lanDown: 0)],
        proxyAttrs: [ProxyAttributionRow(proxyProcess: "ghost-proxy", appProcess: "Cursor", displayName: "Cursor", bundleId: "", path: "", estWanUp: 90_000_000, estWanDown: 90_000_000)],
        overrides: [:]
    )
    let orphanTotalUp = orphanMerged.allActive.reduce(UInt64(0)) { $0 + $1.wanUp }
    expect(orphanTotalUp == 10_000_000, "Orphan proxy attribution without parent core row must be clamped to 0 (expected 10M, got \(orphanTotalUp))")

    // 9. Privacy Masking (2001::, ::ffff:, /24 CIDR, Composite Strings, SSID) & Dual-Unit Formatting
    expect(Fmt.maskIP("2001::", masked: true) == "2001:••••", "Single-group compressed IPv6 2001:: must be masked (got \(Fmt.maskIP("2001::", masked: true)))")
    expect(Fmt.maskIP("::ffff:114.221.35.88", masked: true) == "::ffff:114.•••.•••.88", "IPv4-mapped IPv6 must mask embedded IPv4 (got \(Fmt.maskIP("::ffff:114.221.35.88", masked: true)))")
    expect(Fmt.maskIP("203.0.113.0/24", masked: true) == "203.•••.•••.0/24", "CIDR /24 key must mask middle octets (got \(Fmt.maskIP("203.0.113.0/24", masked: true)))")
    expect(Fmt.maskIP("网关 192.168.31.1", masked: true) == "网关 192.•••.•••.1", "Composite string with embedded IPv4 must be masked (got \(Fmt.maskIP("网关 192.168.31.1", masked: true)))")
    expect(Fmt.maskSSID("HomeWiFi_5G", masked: true) != "HomeWiFi_5G", "Fmt.maskSSID must redact real Wi-Fi SSIDs")
    let bitsPair = Fmt.primaryAndSecondaryRate(12_500_000, unit: .bitsPerSec)
    expect(bitsPair.primary.contains("Mbps") && bitsPair.secondary.contains("MB/s"), "primaryAndSecondaryRate in bits mode must pair Mbps with MB/s, never duplicate Mbps (got \(bitsPair))")

    // 10. DST 23h/25h Enumeration & Fall-Back Distinct Hour Keys (America/New_York)
    if let nyTZ = TimeZone(identifier: "America/New_York") {
        var nyCal = Calendar(identifier: .gregorian)
        nyCal.timeZone = nyTZ
        let springDate = nyCal.date(from: DateComponents(year: 2026, month: 3, day: 8, hour: 12))!
        let fallDate = nyCal.date(from: DateComponents(year: 2026, month: 11, day: 1, hour: 12))!
        let springHours = TimeBucket.hoursInDay(springDate, calendar: nyCal)
        let fallHours = TimeBucket.hoursInDay(fallDate, calendar: nyCal)
        expect(springHours.count == 23, "DST spring-forward day must yield 23 hour buckets (got \(springHours.count))")
        expect(fallHours.count == 25, "DST fall-back day must yield 25 hour buckets (got \(fallHours.count))")
        let edt0130 = Date(timeIntervalSince1970: TimeInterval(fallHours[1].hourTs + 1800))
        let est0130 = Date(timeIntervalSince1970: TimeInterval(fallHours[2].hourTs + 1800))
        let hKey1 = TimeBucket.startOfHour(edt0130, calendar: nyCal)
        let hKey2 = TimeBucket.startOfHour(est0130, calendar: nyCal)
        expect(hKey2 - hKey1 == 3600, "Two repeated 01:30 hours on DST fall-back must produce distinct hour keys 3600s apart (got \(hKey1) vs \(hKey2))")
    }

    // 11. UploadEventDetector 61s Gap Protection, Proxied Single-App Hourly Query & DB File Permissions
    let dbURL2 = tmpDir.appendingPathComponent("nm_regression_r2_\(ProcessInfo.processInfo.processIdentifier).sqlite")
    defer {
        try? FileManager.default.removeItem(at: dbURL2)
        try? FileManager.default.removeItem(atPath: dbURL2.path + "-wal")
        try? FileManager.default.removeItem(atPath: dbURL2.path + "-shm")
    }
    let db2 = Database(customURL: dbURL2)
    if let attrs = try? FileManager.default.attributesOfItem(atPath: dbURL2.path),
       let posix = attrs[.posixPermissions] as? Int {
        expect((posix & 0o777) == 0o600, "SQLite database file must enforce 0600 permissions (got \(String(posix, radix: 8)))")
    }

    let detector = UploadEventDetector()
    let t0 = Date(timeIntervalSince1970: 1_764_600_000)
    let ev1 = detector.processSample(now: t0, locationId: "loc_a", wanUpRateBps: 5_000_000, wanUpDeltaBytes: 10_000_000, isIdle: false, thresholdMbps: 1.0, minDurationSeconds: 60, appSlices: [], destSlices: [], db: db2)
    let evGap = detector.processSample(now: t0.addingTimeInterval(61), locationId: "loc_a", wanUpRateBps: 5_000_000, wanUpDeltaBytes: 10_000_000, isIdle: false, thresholdMbps: 1.0, minDurationSeconds: 60, appSlices: [], destSlices: [], db: db2)
    expect(ev1 == nil && evGap == nil, "Two isolated upload blips 61s apart with no intermediate samples must NOT form a continuous 60s event")

    // Proxied single-app hourly query + per-hour proxy budget clamping
    let testLoc = db2.registerOrTouchLocation(DetectedNetworkLocation(
        locationId: "loc_test_isp",
        suggestedName: "家庭光纤",
        ssid: "HomeFiber",
        gatewayIP: "192.168.1.1",
        gatewayMAC: "aa:11:22:33:44:55",
        interfaceName: "en0",
        isHotspotLikely: false
    ))
    let hTs = 1_764_576_000
    _ = db2.flushBatch(
        minutes: [:],
        hours: [Database.HourLocKey(hourTs: hTs, locationId: testLoc.locationId): TrafficBucket(wanUp: 80_000_000, wanDown: 150_000_000, totalUp: 80_000_000, totalDown: 150_000_000)],
        procHours: [Database.HourLocKey(hourTs: hTs, locationId: testLoc.locationId): [
            "verge-mihomo": Database.ProcessDeltaRecord(process: "verge-mihomo", bundleId: "", path: "", wanUp: 80_000_000, wanDown: 150_000_000)
        ]],
        proxyAttrHours: [Database.HourLocKey(hourTs: hTs, locationId: testLoc.locationId): [
            "verge-mihomo|claude": Database.ProxyAttributionRecord(proxyProcess: "verge-mihomo", appProcess: "claude", bundleId: "", path: "", estWanUp: 120_000_000, estWanDown: 90_000_000)
        ]],
        destHours: [:],
        bootTime: 1000,
        ifLast: [:],
        lastLocationId: testLoc.locationId
    )
    let claudeHourly = db2.querySingleAppHourlyRaw(processes: ["claude"], from: hTs - 3600, to: hTs + 3600, locationFilter: .ispCountedOnly, includeProxyAttribution: true)
    expect(claudeHourly[hTs]?.wanUp == 80_000_000 && claudeHourly[hTs]?.wanDown == 90_000_000, "querySingleAppHourlyRaw must include proxied attribution clamped to parent core's 80M wanUp (got \(String(describing: claudeHourly[hTs])))")

    // 12. SQLite v2 -> v3 Atomic Migration Rollback on Conflict
    let migURL = tmpDir.appendingPathComponent("nm_mig_conflict_\(ProcessInfo.processInfo.processIdentifier).sqlite")
    defer {
        try? FileManager.default.removeItem(at: migURL)
        try? FileManager.default.removeItem(atPath: migURL.path + "-wal")
        try? FileManager.default.removeItem(atPath: migURL.path + "-shm")
    }
    var rawMig: OpaquePointer?
    if sqlite3_open(migURL.path, &rawMig) == SQLITE_OK, let rawMig {
        // Legacy v2 schema WITHOUT location_id, plus a conflicting pre-existing samples_minute_v3 lacking expected schema
        sqlite3_exec(rawMig, """
        CREATE TABLE samples_minute (ts INTEGER PRIMARY KEY, wan_up INTEGER, wan_down INTEGER, lan_up INTEGER, lan_down INTEGER, total_up INTEGER, total_down INTEGER);
        CREATE TABLE totals_hour (hour_ts INTEGER PRIMARY KEY, wan_up INTEGER, wan_down INTEGER, lan_up INTEGER, lan_down INTEGER, total_up INTEGER, total_down INTEGER);
        CREATE TABLE usage_hour (hour_ts INTEGER, process TEXT, bundle_id TEXT, path TEXT, wan_up INTEGER, wan_down INTEGER, lan_up INTEGER, lan_down INTEGER, PRIMARY KEY(hour_ts, process));
        CREATE TABLE proxy_attribution_hour (hour_ts INTEGER, proxy_process TEXT, app_process TEXT, bundle_id TEXT, path TEXT, est_wan_up INTEGER, est_wan_down INTEGER, PRIMARY KEY(hour_ts, proxy_process, app_process));
        CREATE TABLE samples_minute_v3 (bad_col INTEGER NOT NULL CHECK(bad_col > 999999));
        INSERT INTO totals_hour VALUES (1764576000, 100, 200, 0, 0, 100, 200);
        INSERT INTO samples_minute VALUES (1764576000, 100, 200, 0, 0, 100, 200);
        """, nil, nil, nil)
        sqlite3_close(rawMig)
    }
    _ = Database(customURL: migURL)
    var checkMig: OpaquePointer?
    if sqlite3_open(migURL.path, &checkMig) == SQLITE_OK, let checkMig {
        var s1: OpaquePointer?
        var s2: OpaquePointer?
        let hasHourLoc = sqlite3_prepare_v2(checkMig, "SELECT location_id FROM totals_hour LIMIT 1;", -1, &s1, nil) == SQLITE_OK
        let hasMinLoc = sqlite3_prepare_v2(checkMig, "SELECT location_id FROM samples_minute LIMIT 1;", -1, &s2, nil) == SQLITE_OK
        sqlite3_finalize(s1)
        sqlite3_finalize(s2)
        sqlite3_close(checkMig)
        expect(hasHourLoc == hasMinLoc, "v2->v3 migration must never commit a split schema where totals_hour has location_id (\(hasHourLoc)) != samples_minute (\(hasMinLoc))")
    }

    // 13. SafeProcessRunner Concurrent Timeout FD Safety
    let fdGroup = DispatchGroup()
    let fdLock = NSLock()
    var socketFailureCount = 0
    for _ in 0..<12 {
        fdGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            _ = SafeProcessRunner.run(executable: "/bin/sleep", arguments: ["5"], timeout: 0.04)
            let s = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
            if s < 0 {
                fdLock.lock(); socketFailureCount += 1; fdLock.unlock()
            } else {
                close(s)
            }
            fdGroup.leave()
        }
    }
    await withCheckedContinuation { done in
        fdGroup.notify(queue: .main) { done.resume() }
    }
    expect(socketFailureCount == 0, "Concurrent SafeProcessRunner timeouts must not corrupt or exhaust socket FDs")

    // 14. Hard Deadline SafeProcessRunner Timeout When Grandchild Holds Stdout (R2-P2-01)
    let tStart = CFAbsoluteTimeGetCurrent()
    let subOut = SafeProcessRunner.run(
        executable: "/bin/sh",
        arguments: ["-c", "(sleep 1.2) & sleep 1.2"],
        timeout: 0.12
    )
    let elapsed = CFAbsoluteTimeGetCurrent() - tStart
    expect(subOut?.timedOut == true, "SafeProcessRunner must report timedOut == true when command exceeds deadline")
    expect(elapsed < 0.45, "SafeProcessRunner 120ms timeout must return promptly (<450ms) even if grandchild inherits stdout, got \(String(format: "%.3f", elapsed))s")

    // 15. InterfaceSampler Dual-Read (netstat t0 vs sysctl t1) Zero Double-Count Conservation (R2-P1-02)
    do {
        final class MockIfClock: @unchecked Sendable {
            var fakeNow = Date(timeIntervalSince1970: 1_700_000_000)
            var sysctlSeq: [[String: IfStat]] = []
            var netstatSeq: [[String: IfStat]] = []
            var sysIdx = 0
            var netIdx = 0
        }
        let mock = MockIfClock()
        mock.sysctlSeq = [
            ["en0": IfStat(ibytes: 350_000, obytes: 350_000)],   // initializeBaseline postSysctl (t1: +100k arrived after netstat t0=250k)
            ["en0": IfStat(ibytes: 350_000, obytes: 350_000)],   // tick 1 (no new traffic -> must be 0!)
        ]
        for step in 1...58 {
            let v = UInt64(350_000 + step * 17_241)
            mock.sysctlSeq.append(["en0": IfStat(ibytes: v, obytes: v)])
        }
        mock.sysctlSeq.append(["en0": IfStat(ibytes: 1_450_000, obytes: 1_450_000)]) // tick 60 postSysctl (t1: +100k arrived after netstat t0=1,350,000)
        mock.sysctlSeq.append(["en0": IfStat(ibytes: 1_450_000, obytes: 1_450_000)]) // tick 61 (no new traffic -> must be 0!)

        mock.netstatSeq = [
            ["en0": IfStat(ibytes: 250_000, obytes: 250_000)],       // initializeBaseline netstat (t0)
            ["en0": IfStat(ibytes: 1_350_000, obytes: 1_350_000)],   // tick 60 periodic netstat (t0)
        ]
        let sampler = InterfaceSampler(
            sysctlProvider: {
                let idx = min(mock.sysIdx, mock.sysctlSeq.count - 1)
                mock.sysIdx += 1
                return mock.sysctlSeq[idx]
            },
            netstatProvider: {
                let idx = min(mock.netIdx, mock.netstatSeq.count - 1)
                mock.netIdx += 1
                return mock.netstatSeq[idx]
            },
            bootTimeProvider: { 1000 },
            nowProvider: { mock.fakeNow }
        )

        let gap = sampler.initializeBaseline(savedBootTime: 1000, savedIfLast: ["en0": [100_000, 100_000]])
        expect(gap.gapDown == 250_000 && gap.gapUp == 250_000, "Cold boot gap must equal exact increase from saved 100k to aligned 350k (got \(gap.gapDown))")

        var totalDeltaDown = gap.gapDown
        mock.fakeNow = mock.fakeNow.addingTimeInterval(2.0)
        let firstTick = sampler.sample()
        expect(firstTick.deltaDown == 0 && firstTick.deltaUp == 0, "First tick with unchanged sysctl (350k) must report 0 delta, never double-counting [t0, t1] 100k")
        totalDeltaDown &+= firstTick.deltaDown

        for _ in 2...61 {
            mock.fakeNow = mock.fakeNow.addingTimeInterval(2.0)
            let s = sampler.sample()
            totalDeltaDown &+= s.deltaDown
        }
        expect(sampler.cumulative64["en0"]?.ibytes == 1_450_000, "Cumulative64 must match exact 1,450,000 snapshot (got \(String(describing: sampler.cumulative64["en0"]?.ibytes)))")
        expect(100_000 + totalDeltaDown == 1_450_000, "Saved(100k) + sum(deltas)(\(totalDeltaDown)) must equal exact final truth 1,450,000 without double counting")
    }

    TrafficAccountingTests.run()

    // 16. Bounded 2D Matrix Apportionment Across Hour/Location Buckets (R2-P1-01)
    do {
        let m2 = TrafficCollector.apportionMatrix(itemTotals: [1, 1], bucketCaps: [1, 1])
        let col0 = m2[0][0] + m2[1][0]
        let col1 = m2[0][1] + m2[1][1]
        let row0 = m2[0][0] + m2[0][1]
        let row1 = m2[1][0] + m2[1][1]
        expect(col0 == 1 && col1 == 1 && row0 == 1 && row1 == 1, "2x1B items across 2x1B buckets must allocate 1B per bucket and 1B per item (got \(m2))")

        let items: [UInt64] = [3, 5, 7, 2]
        let caps: [UInt64] = [4, 6, 8]
        let mat = TrafficCollector.apportionMatrix(itemTotals: items, bucketCaps: caps)
        for i in items.indices {
            let rSum = mat[i].reduce(0, +)
            expect(rSum == items[i], "Row \(i) sum \(rSum) must equal item total \(items[i])")
        }
        for j in caps.indices {
            let cSum = items.indices.reduce(UInt64(0)) { $0 + mat[$1][j] }
            expect(cSum <= caps[j], "Bucket \(j) sum \(cSum) must never exceed bucket cap \(caps[j])")
        }
    }

    // 17. Cross-Hour Orphan Proxy Attribution Must Not Borrow Previous Hour's Parent Core Quota (R2-P1-04)
    do {
        let orphanDBURL = tmpDir.appendingPathComponent("orphan_proxy_\(ProcessInfo.processInfo.processIdentifier).sqlite")
        defer {
            try? FileManager.default.removeItem(at: orphanDBURL)
            try? FileManager.default.removeItem(atPath: orphanDBURL.path + "-wal")
            try? FileManager.default.removeItem(atPath: orphanDBURL.path + "-shm")
        }
        let orphanDB = Database(customURL: orphanDBURL)
        let h1 = 1_710_000_000
        let h2 = h1 + 3600
        let k1 = Database.HourLocKey(hourTs: h1, locationId: "loc_home")
        let k2 = Database.HourLocKey(hourTs: h2, locationId: "loc_home")
        let okFlush = orphanDB.flushBatch(
            minutes: [:],
            hours: [
                k1: TrafficBucket(wanUp: 100, wanDown: 100, lanUp: 0, lanDown: 0, totalUp: 100, totalDown: 100, idleWanUp: 0),
                k2: TrafficBucket(wanUp: 0, wanDown: 0, lanUp: 0, lanDown: 0, totalUp: 0, totalDown: 0, idleWanUp: 0),
            ],
            procHours: [
                k1: ["verge-mihomo": Database.ProcessDeltaRecord(process: "verge-mihomo", bundleId: "", path: "", wanUp: 100, wanDown: 100, lanUp: 0, lanDown: 0, idleWanUp: 0)]
            ],
            proxyAttrHours: [
                k2: ["verge-mihomo|claude": Database.ProxyAttributionRecord(proxyProcess: "verge-mihomo", appProcess: "claude", bundleId: "", path: "/usr/local/bin/claude", estWanUp: 80, estWanDown: 80, estIdleWanUp: 0)]
            ],
            destHours: [:],
            bootTime: 1000,
            ifLast: [:],
            lastLocationId: "loc_home"
        )
        expect(okFlush, "Orphan proxy test batch must commit")

        let h2Single = orphanDB.querySingleAppHourlyRaw(processes: ["claude"], from: h2, to: h2 + 3600, locationFilter: .allLocations, includeProxyAttribution: true)
        expect((h2Single[h2]?.wanUp ?? 0) == 0, "Orphan proxy row in hour 2 with no parent core must clamp to 0B (got \(h2Single[h2]?.wanUp ?? 0))")

        let rawApps = orphanDB.queryAppUsageRaw(from: h1, to: h2 + 3600, locationFilter: .allLocations, categoryOverrides: [:])
        let attrs = orphanDB.queryProxyAttributionRaw(from: h1, to: h2 + 3600, locationFilter: .allLocations)
        let merged = ProxyAttributionEngine.merge(rawProcs: rawApps, proxyAttrs: attrs, overrides: [:]).allActive
        let coreRow = merged.first(where: { $0.process == "verge-mihomo" })
        let claudeRow = merged.first(where: { $0.process == "claude" })
        let coreUp = coreRow?.wanUp ?? 0
        expect(coreUp == 100 && claudeRow == nil, "Hour 1 parent core must retain full 100B and not lend 80B to Hour 2 orphan attribution (core=\(coreUp))")
    }

    // 18. StreamingNettopSession Immediate Idle Sealing & Stale Session EOF Isolation (AGY-R2-P0-01 & Codex-R2-P2-06)
    do {
        let session = StreamingNettopSession()
        let sid1 = session.debugBeginSyntheticSession()
        let sid2 = session.debugBeginSyntheticSession()
        // Stale EOF from sid1 must NOT mark sid2 unsupported!
        session.debugFeedEOF(sessionId: sid1)
        expect(!session.debugIsUnsupported(), "Stale EOF from old nettop session must never mark active session unsupported")

        let sampleCSV = "time,,interface,state,bytes_in,bytes_out,\n12:00:00,curl.101,en0,Established,1048576,2048,\n"
        session.debugFeedData(Data(sampleCSV.utf8), sessionId: sid2, idleSealDelay: 0.025)
        usleep(70_000)
        let sealed = session.debugLatestCompletedFrame()
        expect(sealed != nil && sealed?.text.contains("curl.101") == true, "StreamingNettopSession must seal frame within ~50ms without waiting 2s for next header")
    }

    // 19. Location Permission SSID In-Place Upgrade & Pre-3.5 Empty-SSID Continuity (AGY-R2-P1-03)
    do {
        let locDBURL = tmpDir.appendingPathComponent("loc_upgrade_\(ProcessInfo.processInfo.processIdentifier).sqlite")
        defer {
            try? FileManager.default.removeItem(at: locDBURL)
            try? FileManager.default.removeItem(atPath: locDBURL.path + "-wal")
            try? FileManager.default.removeItem(atPath: locDBURL.path + "-shm")
        }
        let locDB = Database(customURL: locDBURL)
        let redactedDet = DetectedNetworkLocation(
            locationId: "loc_gw_aabbcc",
            suggestedName: "Wi-Fi (网关 aa:bb)",
            ssid: "",
            gatewayIP: "192.168.1.1",
            gatewayMAC: "aa:bb:cc:11:22:33",
            interfaceName: "en0",
            isHotspotLikely: false
        )
        let r1 = locDB.registerOrTouchLocation(redactedDet)
        expect(r1.name == "Wi-Fi (网关 aa:bb)" && r1.ssid.isEmpty, "Initial unconsented Wi-Fi location should store redacted placeholder")

        let authedDet = DetectedNetworkLocation(
            locationId: "loc_new_hash",
            suggestedName: "HomeWiFi_5G",
            ssid: "HomeWiFi_5G",
            gatewayIP: "192.168.1.1",
            gatewayMAC: "aa:bb:cc:11:22:33",
            interfaceName: "en0",
            isHotspotLikely: false
        )
        let r2 = locDB.registerOrTouchLocation(authedDet)
        let allLocs = locDB.fetchAllLocationsForExport()
        expect(r2.locationId == r1.locationId && allLocs.count == 1, "Granting Location permission must reuse existing gateway MAC location_id without splitting ledger")
        expect(r2.name == "HomeWiFi_5G" && r2.ssid == "HomeWiFi_5G", "Auto-generated placeholder Wi-Fi name must upgrade in-place to real SSID (got \(r2.name))")
    }

    // 20. Embedded Key-Value / Fullwidth Punctuation IPv6 Masking & Scoped Privacy JSON Export (R2-P2-07 & R2-P2-03)
    do {
        expect(Fmt.maskIP("resolver=2001:db8::1", masked: true) == "resolver=2001:••••:1", "Key=value IPv6 must be masked")
        expect(Fmt.maskIP("IPv6：2001:db8::1", masked: true) == "IPv6：2001:••••:1", "Fullwidth colon IPv6 must be masked")
        expect(Fmt.maskIP("IPv6:2001:db8::1", masked: true) == "IPv6:2001:••••:1", "ASCII label IPv6:2001:db8::1 must mask without eating '6'")

        let expDBURL = tmpDir.appendingPathComponent("export_scope_\(ProcessInfo.processInfo.processIdentifier).sqlite")
        defer {
            try? FileManager.default.removeItem(at: expDBURL)
            try? FileManager.default.removeItem(atPath: expDBURL.path + "-wal")
            try? FileManager.default.removeItem(atPath: expDBURL.path + "-shm")
        }
        let expDB = Database(customURL: expDBURL)
        let offRec = expDB.registerOrTouchLocation(DetectedNetworkLocation(
            locationId: "loc_office",
            suggestedName: "CorpSecretWiFi",
            ssid: "CorpSecretWiFi",
            gatewayIP: "10.0.1.1",
            gatewayMAC: "11:22:33:44:55:66",
            interfaceName: "en0",
            isHotspotLikely: false
        ))
        _ = expDB.registerOrTouchLocation(DetectedNetworkLocation(
            locationId: "loc_hotel",
            suggestedName: "PrivateHotelSSID",
            ssid: "PrivateHotelSSID",
            gatewayIP: "172.16.1.1",
            gatewayMAC: "aa:bb:cc:dd:ee:99",
            interfaceName: "en0",
            isHotspotLikely: false
        ))
        if let jsonData = TrafficExporter.generateFullJSON(
            db: expDB,
            locationFilter: .single(offRec.locationId),
            includeAllLocations: false,
            maskSensitiveInfo: true
        ), let jsonText = String(data: jsonData, encoding: .utf8) {
            expect(!jsonText.contains("PrivateHotelSSID") && !jsonText.contains("loc_hotel"), "Scoped single-location JSON export must exclude other network locations")
            expect(!jsonText.contains("CorpSecretWiFi"), "Privacy-masked JSON export must mask raw Wi-Fi SSID")
        } else {
            expect(false, "Scoped JSON export must encode valid UTF-8 JSON")
        }
    }

    await ExportAndTimeTests.run()

    // 21. CCMonitor Capabilities: Native 20B STUN Codec, Zero-Plaintext Env Masking, Multi-TZ Safeguard & Reversible Clash Netblock YAML
    do {
        // 21a. RFC 5389 STUN 20-byte request & XOR-MAPPED-ADDRESS IPv4 / IPv6 decoding
        let fixedTx: [UInt8] = [1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12]
        let (reqPkt, outTx) = STUNCodec.buildBindingRequest(transactionID: fixedTx)
        expect(reqPkt.count == 20 && outTx == fixedTx && reqPkt[0] == 0x00 && reqPkt[1] == 0x01, "STUN Binding Request must be exact 20 bytes")

        // Construct XOR-MAPPED-ADDRESS for 203.0.113.45 (203^0x21, 0^0x12, 113^0xA4, 45^0x42)
        var v4Resp: [UInt8] = [
            0x01, 0x01, 0x00, 0x0C,
            0x21, 0x12, 0xA4, 0x42
        ] + fixedTx + [
            0x00, 0x20, 0x00, 0x08,
            0x00, 0x01, 0x12, 0x34,
            203 ^ 0x21, 0 ^ 0x12, 113 ^ 0xA4, 45 ^ 0x42
        ]
        expect(STUNCodec.parseBindingResponse(v4Resp, expectedTransactionID: fixedTx) == "203.0.113.45", "STUN XOR-MAPPED-ADDRESS IPv4 must decode accurately")
        expect(STUNCodec.parseBindingResponse(v4Resp, expectedTransactionID: Array(repeating: 9, count: 12)) == nil, "STUN response with mismatched transaction ID must be rejected")

        // Construct XOR-MAPPED-ADDRESS for IPv6 2001:db8::1
        let rawV6: [UInt8] = [0x20, 0x01, 0x0d, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1]
        let xorPad: [UInt8] = STUNCodec.magicCookie + fixedTx
        let xoredV6 = (0..<16).map { rawV6[$0] ^ xorPad[$0] }
        let v6Resp: [UInt8] = [
            0x01, 0x01, 0x00, 0x18,
            0x21, 0x12, 0xA4, 0x42
        ] + fixedTx + [
            0x00, 0x20, 0x00, 0x14,
            0x00, 0x02, 0x12, 0x34
        ] + xoredV6
        expect(STUNCodec.parseBindingResponse(v6Resp, expectedTransactionID: fixedTx) == "2001:db8::1", "STUN XOR-MAPPED-ADDRESS IPv6 must decode accurately")
        _ = v4Resp.popLast()

        // 21b. Strict Secret & Proxy Credential Masking (Zero Plaintext)
        let maskedKey = AICLIEnvironmentAuditor.maskSensitiveEnvValue(key: "ANTHROPIC_API_KEY", value: "sk-ant-api03-supersecret999")
        expect(!maskedKey.contains("sk-ant") && !maskedKey.contains("999") && maskedKey.contains("••••••••"), "API Key masking must never leak prefix or suffix characters")
        let maskedProxy = AICLIEnvironmentAuditor.maskSensitiveEnvValue(key: "HTTPS_PROXY", value: "http://myuser:mypass123@127.0.0.1:7897")
        expect(!maskedProxy.contains("myuser") && !maskedProxy.contains("mypass123") && maskedProxy.contains("127.0.0.1:7897"), "Proxy URL masking must strip user:password credentials")

        // 21c. Multi-Timezone Country Safeguard
        let usNoCityTZ = AICLIEnvironmentAuditor.evaluateTimezoneConsistency(
            localTZIdentifier: "America/Los_Angeles",
            exitTZIdentifier: "",
            exitCountryCode: "US"
        )
        expect(usNoCityTZ.level == .notice && usNoCityTZ.badge.contains("US"), "Multi-timezone country US without city IANA TZ must not blind-pass")
        let jpMatchTZ = AICLIEnvironmentAuditor.evaluateTimezoneConsistency(
            localTZIdentifier: "Asia/Shanghai",
            exitTZIdentifier: "Asia/Tokyo",
            exitCountryCode: "JP"
        )
        expect(jpMatchTZ.level == .normal, "Asia/Shanghai vs Asia/Tokyo (1h diff) should pass as natural adjacent timezone")

        // 21d. Clash CLI Netblock Reversible YAML Transformation & 15-Domain Anti-Ban Rules
        let origYAML = """
        mixed-port: 7897
        find-process-mode: off
        rules:
          - DOMAIN-SUFFIX,claude.ai,AI-Sticky
          - MATCH,DIRECT
        """
        let blockedYAML = MihomoControllerClient.transformYAMLForCLINetblock(yaml: origYAML, enable: true)
        expect(blockedYAML.contains("find-process-mode: strict"), "Enabling CLI netblock must upgrade find-process-mode to strict")
        expect(blockedYAML.contains("- PROCESS-NAME,claude,REJECT # netmeter:cli-netblock"), "Enabling CLI netblock must prepend PROCESS-NAME,claude,REJECT")
        let restoredYAML = MihomoControllerClient.transformYAMLForCLINetblock(yaml: blockedYAML, enable: false)
        expect(!restoredYAML.contains("netmeter:cli-netblock") && restoredYAML.contains("find-process-mode: off"), "Disabling CLI netblock must remove rule and restore original find-process-mode: off")

        let mergeOnce = MihomoControllerClient.injectAntiBanRulesIntoMergeYAML(yaml: "prepend-rules: []", groupName: "Claude-US")
        let mergeTwice = MihomoControllerClient.injectAntiBanRulesIntoMergeYAML(yaml: mergeOnce, groupName: "Claude-US")
        expect(mergeOnce == mergeTwice && mergeTwice.contains("DOMAIN-SUFFIX,datadoghq.com,Claude-US") && mergeTwice.contains("AND,((NETWORK,UDP),(DST-PORT,5349)),REJECT"), "Merge.yaml anti-ban rule injection must be idempotent and UDP-scope STUN 5349")

        let clashSnippet = AIGuardService.generateAntiBanRules(format: .clashMihomo, groupName: "AI-Fixed")
        expect(clashSnippet.contains("challenges.cloudflare.com") && clashSnippet.contains("browser-intake-datadoghq.com") && clashSnippet.contains("AND,((NETWORK,UDP),(DST-PORT,5349)),REJECT"), "Generated Clash snippet must include Turnstile, Datadog, and UDP-scoped STUN 5349")
    }

    // 22. AGY × Codex Architecture Cross-Review P0 Regressions
    do {
        // 22a. 4-node STUN timeout must NEVER report green/blocked (must be .inconclusiveTimeout / .notice)
        let timeoutNodes: [(index: Int, isDomestic: Bool, node: STUNProbeNodeResult)] = (0..<4).map { idx in
            (idx, idx >= 2, STUNProbeNodeResult(stunName: "n\(idx)", stunServer: "192.0.2.1:3478", reflexiveIP: nil, latencyMs: nil, isRealISPLeak: false))
        }
        let stunTimeoutSummary = STUNLeakProbe.evaluateSummary(
            collected: timeoutNodes,
            knownDirectIPv4: "203.0.113.9",
            knownDirectIPv6: "",
            proxyExitIP: "198.51.100.8",
            proxyCountryCode: "US",
            hasProxyOrTUN: true
        )
        expect(stunTimeoutSummary.outcome == .inconclusiveTimeout && stunTimeoutSummary.level == .notice && !stunTimeoutSummary.hasLeak, "All-timeout STUN must report inconclusiveTimeout (.notice), never green 'blocked'")

        // 22b. Truncated STUN packet (declared length > buffer) must be rejected
        let tx: [UInt8] = Array(1...12)
        let truncatedSTUN: [UInt8] = [
            0x01, 0x01, 0x00, 0x10, // Declares 16 bytes body, but only 12 bytes follow
            0x21, 0x12, 0xA4, 0x42
        ] + tx + [
            0x00, 0x01, 0x00, 0x08,
            0x00, 0x01, 0x12, 0x34,
            198, 51, 100, 7
        ]
        expect(STUNCodec.parseBindingResponse(truncatedSTUN, expectedTransactionID: tx) == nil, "Truncated STUN response shorter than declared length must return nil")

        // 22c. Trace response missing ISO country `loc` must NOT turn green (.evidenceInsufficient)
        let missingLocLane = AISplitExitProbeEngine.buildTraceLaneResult(
            parsed: (ip: "198.51.100.22", loc: "", colo: "LAX"),
            httpStatus: 200,
            sourceTag: "claude.ai",
            pathMode: "系统路由",
            rttMs: 120,
            isAITarget: true
        )
        expect(missingLocLane.state == .evidenceInsufficient && missingLocLane.level == .notice, "Missing loc in trace must report evidenceInsufficient (.notice), never green")

        // 22d. Non-empty flow-sequence YAML `prepend-rules: ["A", "B"]` must expand cleanly without mixed invalid YAML, and preserve cli-netblock top priority
        let flowYAML = #"prepend-rules: ["DOMAIN-SUFFIX,foo.com,Proxy", "MATCH,DIRECT"]"#
        let withNetblock = MihomoControllerClient.transformYAMLForCLINetblock(yaml: flowYAML, enable: true, isMergeProfile: true)
        let withRepairAfterNetblock = MihomoControllerClient.injectAntiBanRulesIntoMergeYAML(yaml: withNetblock, groupName: "AI-Fixed")
        let yamlLines = withRepairAfterNetblock.components(separatedBy: "\n")
        expect(!withRepairAfterNetblock.contains("prepend-rules: ["), "Non-empty flow sequence must expand to block sequence so YAML stays valid")
        expect(withRepairAfterNetblock.contains("- DOMAIN-SUFFIX,foo.com,Proxy"), "Existing flow-sequence items must be preserved after expansion")
        if let nbIdx = yamlLines.firstIndex(where: { $0.contains("PROCESS-NAME,claude,REJECT") }),
           let ruleIdx = yamlLines.firstIndex(where: { $0.contains("DOMAIN-SUFFIX,anthropic.com,AI-Fixed") }) {
            expect(nbIdx < ruleIdx, "cli-netblock rule must stay ahead of domain rules even if repair block is injected afterward")
        } else {
            expect(false, "Both netblock and domain rules must exist in expanded YAML")
        }

        // 22e. Process classifier must NOT misclassify editors/commands whose arguments mention .app paths, and must skip `-e` script body
        expect(AIGuardService.classifyAIProcessCommand("/usr/bin/vim /Applications/Claude.app/Contents/Info.plist") == nil, "vim editing a file inside Claude.app must not be classified as Claude Desktop")
        expect(AIGuardService.classifyAIProcessCommand("node -e \"console.log('claude')\" server.js") == nil, "node -e inline eval mentioning claude must not be classified as Claude CLI")
        expect(AIGuardService.classifyAIProcessCommand("/Applications/Cursor.app/Contents/MacOS/Cursor --inspect=0")?.displayName == "Cursor", "Real Cursor.app binary must be classified as Cursor")

        // 22f. URL query / fragment credentials & quoted `#` in YAML scalar
        let maskedBaseURL = AICLIEnvironmentAuditor.maskSensitiveEnvValue(
            key: "ANTHROPIC_BASE_URL",
            value: "https://bob:topsecret@gateway.example.com:8443/v1/messages?api_key=sk-999#tok"
        )
        expect(maskedBaseURL == "https://***@gateway.example.com:8443", "URL masking must strip user:pass, path, query token, and fragment (got \(maskedBaseURL))")
        expect(MihomoControllerClient.cleanYAMLScalar("\"my#secret#123\" # comment") == "my#secret#123", "cleanYAMLScalar must preserve '#' inside quotes while stripping trailing comment")

        // 22g. Strict HTTP parser rejects truncated Content-Length and negative chunk size
        let truncatedHTTP = Data("HTTP/1.1 200 OK\r\nContent-Length: 50\r\n\r\n{\"ok\":true}".utf8)
        expect(MihomoControllerClient.parseStrictHTTPResponse(truncatedHTTP) == nil, "Truncated HTTP body shorter than Content-Length must be rejected")
        let negChunkHTTP = Data("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n-5\r\nhello\r\n0\r\n\r\n".utf8)
        expect(MihomoControllerClient.parseStrictHTTPResponse(negChunkHTTP) == nil, "Negative chunk size in chunked HTTP response must be rejected")

        // 22h. Runtime YAML injection must never corrupt `sub-rules:` or indented `  rules:`, and dedicated clean group + marker cleanup must round-trip cleanly
        let sampleRuntimeYAML = """
        mixed-port: 7897
        sub-rules:
          demo:
            - DOMAIN,example.com,DIRECT
        dns:
          rules:
            - DOMAIN,dns.google,DIRECT
        proxy-groups:
          - name: "🚀 节点选择"
            type: select
            proxies: [DIRECT, US-01]
        rules:
          - MATCH,🚀 节点选择
        """
        let injectedRuntime = MihomoControllerClient.injectAntiBanConfigIntoYAML(
            yaml: sampleRuntimeYAML,
            isMergeFile: false,
            groupName: MihomoControllerClient.dedicatedCleanGroupName,
            createDedicatedCleanGroup: true
        )
        expect(injectedRuntime.contains("sub-rules:\n  demo:"), "sub-rules section must remain untouched")
        expect(injectedRuntime.contains("dns:\n  rules:\n    - DOMAIN,dns.google,DIRECT"), "indented dns.rules section must remain untouched")
        expect(injectedRuntime.contains("include-all: true"), "dedicated clean group must declare include-all: true")
        expect(injectedRuntime.contains("DOMAIN-SUFFIX,claude.ai,\(MihomoControllerClient.dedicatedCleanGroupName)"), "claude.ai rule must point to dedicated clean group")
        let strippedRuntime = MihomoControllerClient.stripNetMeterRepairMarkers(from: injectedRuntime)
        expect(strippedRuntime == sampleRuntimeYAML, "stripNetMeterRepairMarkers must cleanly restore exact original runtime YAML")
    }

    // 23. Symmetric idleWanDown SQLite Migration, Proxied App Sparkline Propagation & Fake-IP Hostname Priority
    do {
        // 23a. Lossless ALTER TABLE migration of idle_wan_down on existing v3 schema + round-trip query
        let symURL = tmpDir.appendingPathComponent("nm_sym_idle_\(ProcessInfo.processInfo.processIdentifier).sqlite")
        defer {
            try? FileManager.default.removeItem(at: symURL)
            try? FileManager.default.removeItem(atPath: symURL.path + "-wal")
            try? FileManager.default.removeItem(atPath: symURL.path + "-shm")
        }
        var rawSym: OpaquePointer?
        if sqlite3_open(symURL.path, &rawSym) == SQLITE_OK, let rawSym {
            sqlite3_exec(rawSym, """
            CREATE TABLE locations (location_id TEXT PRIMARY KEY, name TEXT, ssid TEXT, gateway_ip TEXT, gateway_mac TEXT, interface_name TEXT, include_in_isp INTEGER, last_seen_ts INTEGER);
            CREATE TABLE samples_minute (ts INTEGER, location_id TEXT, wan_up INTEGER, wan_down INTEGER, lan_up INTEGER, lan_down INTEGER, total_up INTEGER, total_down INTEGER, idle_wan_up INTEGER, PRIMARY KEY(ts, location_id));
            CREATE TABLE totals_hour (hour_ts INTEGER, location_id TEXT, wan_up INTEGER, wan_down INTEGER, lan_up INTEGER, lan_down INTEGER, total_up INTEGER, total_down INTEGER, idle_wan_up INTEGER, PRIMARY KEY(hour_ts, location_id));
            """, nil, nil, nil)
            sqlite3_close(rawSym)
        }
        let symDB = Database(customURL: symURL)
        let symLoc = symDB.registerOrTouchLocation(DetectedNetworkLocation(
            locationId: "loc_sym",
            suggestedName: "Home",
            ssid: "Home",
            gatewayIP: "192.168.1.1",
            gatewayMAC: "aa:bb:cc:dd:ee:09",
            interfaceName: "en0",
            isHotspotLikely: false
        ))
        let baseHour = 1_764_576_000
        let symBucket = TrafficBucket(
            wanUp: 12_000_000,
            wanDown: 88_000_000,
            lanUp: 5_000_000,
            lanDown: 15_000_000,
            totalUp: 17_000_000,
            totalDown: 103_000_000,
            idleWanUp: 4_000_000,
            idleWanDown: 33_000_000
        )
        let okSym = symDB.flushBatch(
            minutes: [Database.MinuteLocKey(ts: baseHour, locationId: symLoc.locationId): symBucket],
            hours: [Database.HourLocKey(hourTs: baseHour, locationId: symLoc.locationId): symBucket],
            procHours: [:],
            bootTime: 1000,
            ifLast: [:],
            lastLocationId: symLoc.locationId
        )
        expect(okSym, "flushBatch after idle_wan_down ALTER TABLE migration must succeed")
        let queriedHour = symDB.queryTotalsRaw(from: baseHour - 60, to: baseHour + 3600, locationFilter: .allLocations)
        let queriedMin = symDB.queryMinutesTotalsRaw(from: baseHour - 60, to: baseHour + 3600, locationFilter: .allLocations)
        expect(queriedHour.idleWanDown == 33_000_000 && queriedMin.idleWanDown == 33_000_000, "idleWanDown must round-trip in both totals_hour (\(queriedHour.idleWanDown)) and samples_minute (\(queriedMin.idleWanDown))")

        // 23b. Proxied app trendSparkline propagation in ProxyAttributionEngine
        let coreRow = AppUsageRow(
            process: "verge-mihomo",
            displayName: "verge-mihomo",
            bundleId: "",
            path: "",
            wanUp: 50_000_000,
            wanDown: 200_000_000,
            lanUp: 0,
            lanDown: 0,
            trendSparkline: [0.1, 0.2, 0.5, 0.8, 0.4, 0.6, 0.9, 1.0]
        )
        let chromeAttr = ProxyAttributionRow(
            proxyProcess: "verge-mihomo",
            appProcess: "Google Chrome",
            displayName: "Google Chrome",
            bundleId: "com.google.Chrome",
            path: "/Applications/Google Chrome.app",
            estWanUp: 40_000_000,
            estWanDown: 160_000_000,
            trendSparkline: [0.0, 1000.0, 4000.0, 8000.0, 2000.0, 6000.0, 3000.0, 5000.0]
        )
        let sparkMerged = ProxyAttributionEngine.merge(rawProcs: [coreRow], proxyAttrs: [chromeAttr], overrides: [:]).allActive
        let chromeRow = sparkMerged.first(where: { $0.process == "Google Chrome" })
        expect((chromeRow?.trendSparkline.count ?? 0) == 8 && (chromeRow?.trendSparkline.max() ?? 0) > 0, "100%-proxied app must receive non-zero 8-slot trendSparkline")

        // 23c. DestinationAnalyzer must prefer real SNI/Mihomo hostname over Fake-IP subnet label
        let resolvedFake = DestinationAnalyzer.normalizeDestination(remoteIP: "198.18.0.42", ptrHost: "api.anthropic.com")
        expect(resolvedFake.destKey == "anthropic.com" && resolvedFake.serviceName == "Anthropic", "Fake-IP with known hostname must normalize to anthropic.com / Anthropic instead of Fake-IP placeholder (got \(resolvedFake))")

        // 23d. PopoverSideFlyoutView must hug intrinsic content height (never inflate to tall Top-10 Popover maxAllowedHeight)
        do {
            let flyDBURL = tmpDir.appendingPathComponent("nm_flyout_reg_\(ProcessInfo.processInfo.processIdentifier).sqlite")
            defer {
                try? FileManager.default.removeItem(at: flyDBURL)
                try? FileManager.default.removeItem(atPath: flyDBURL.path + "-wal")
                try? FileManager.default.removeItem(atPath: flyDBURL.path + "-shm")
            }
            let st = AppState(db: Database(customURL: flyDBURL))
            st.diagnostics.ethernetDetail = NetworkInterfaceDetail(kind: .ethernet, bsdName: "en4", hardwarePortName: "Ethernet Adapter (en4)", macAddress: "DA:77:9E:97:B6:6B", mtu: 1500, isConnected: false)
            st.diagnostics.activeTunnels = [ActiveTunnelInfo(bsdName: "utun4", displayName: "TUN 代理", ipv4: "198.18.0.1")]
            let coord = InterfaceHoverCoordinator()
            coord.toggleTrigger(anchor: .ethernetRow, target: .interface(.ethernet))
            let hv = NSHostingView(rootView: AnyView(PopoverSideFlyoutView(appState: st, coordinator: coord)))
            hv.sizingOptions = [.intrinsicContentSize]
            hv.layoutSubtreeIfNeeded()
            let ethFitH = hv.fittingSize.height
            expect(ethFitH > 180 && ethFitH < 360, "Ethernet PopoverSideFlyoutView must hug compact content (~250-320pt), never inflate to 760pt (got \(ethFitH))")
        }

        // 24. 10m / 5m 实时速率趋势图：满屏覆盖（左半屏非空）+ 整桶对齐（历史柱不随秒级跳动）
        do {
            // 构造 620 秒的 1s 采样序列，结束时间落在 10s 桶的第 3 秒（例如 :12）
            let baseTs = 1796295000 // 整 10 秒边界
            var pts: [RatePoint] = []
            for s in 0...612 {
                let ts = baseTs + s
                let up = Double(1000 + (s % 37) * 500)
                let down = Double(2000 + (s % 53) * 800)
                pts.append(RatePoint(
                    timestampMs: ts * 1000,
                    date: Date(timeIntervalSince1970: TimeInterval(ts)),
                    totalUpRate: up,
                    totalDownRate: down,
                    wanUpRate: up,
                    wanDownRate: down,
                    lanUpRate: 0,
                    lanDownRate: 0
                ))
            }

            let slotsT0 = DSCenteredMirroredRateChart.buildSlots(
                points: pts,
                windowSeconds: 600,
                scope: .totalInterface,
                slotCount: 60
            )
            expect(slotsT0.count == 60, "10m chart must produce 60 slots")
            let leftHalfNonZero = slotsT0.prefix(30).filter { $0.downRate > 0 && $0.upRate > 0 }.count
            expect(leftHalfNonZero == 30, "10m chart left half must be fully populated when 10m history exists (got \(leftHalfNonZero)/30)")

            // 推进 1 秒（仍在同一个 10s 桶内：baseTs + 613），历史 59 根柱子与时间戳必须完全静止
            let nextTs = baseTs + 613
            var ptsNext = Array(pts.dropFirst())
            ptsNext.append(RatePoint(
                timestampMs: nextTs * 1000,
                date: Date(timeIntervalSince1970: TimeInterval(nextTs)),
                totalUpRate: 99999,
                totalDownRate: 88888,
                wanUpRate: 99999,
                wanDownRate: 88888,
                lanUpRate: 0,
                lanDownRate: 0
            ))
            let slotsT1 = DSCenteredMirroredRateChart.buildSlots(
                points: ptsNext,
                windowSeconds: 600,
                scope: .totalInterface,
                slotCount: 60
            )
            let allHistoryStable = (0..<60).allSatisfy { i in
                slotsT0[i].date == slotsT1[i].date &&
                abs(slotsT0[i].upRate - slotsT1[i].upRate) < 1e-6 &&
                abs(slotsT0[i].downRate - slotsT1[i].downRate) < 1e-6
            }
            expect(allHistoryStable, "10m all 60 completed slots must remain completely stable on 1s tick")

            // 5m 同样应保持全部 60 根已封口柱静止
            let m5T0 = DSCenteredMirroredRateChart.buildSlots(points: pts, windowSeconds: 300, scope: .totalInterface, slotCount: 60)
            let m5T1 = DSCenteredMirroredRateChart.buildSlots(points: ptsNext, windowSeconds: 300, scope: .totalInterface, slotCount: 60)
            let m5Stable = (0..<60).allSatisfy { i in
                m5T0[i].date == m5T1[i].date &&
                abs(m5T0[i].upRate - m5T1[i].upRate) < 1e-6 &&
                abs(m5T0[i].downRate - m5T1[i].downRate) < 1e-6
            }
            expect(m5Stable, "5m all 60 completed slots must remain completely stable on 1s tick")
        }

        // 25. Mihomo /rules 返回 TitleCase "RuleSet" / "GeoSite" / "Match" 时必须正确命中 AI 规则组而非回落到 MATCH
        do {
            let mockRules: [[String: Any]] = [
                ["type": "RuleSet", "payload": "ai", "proxy": "🤖 AI 服务"],
                ["type": "Match", "payload": "", "proxy": "🚀 节点选择"]
            ]
            let hitClaude = AICLIEnvironmentAuditor.firstMatchingRuleProxy(forDomain: "claude.ai", inOrderedRules: mockRules)
            expect(hitClaude == "🤖 AI 服务", "RuleSet(ai) must match claude.ai instead of falling back to Match (got \(hitClaude ?? "nil"))")
            let hitBaidu = AICLIEnvironmentAuditor.firstMatchingRuleProxy(forDomain: "baidu.com", inOrderedRules: mockRules)
            expect(hitBaidu == "🚀 节点选择", "Non-AI domain must still fall through to Match (got \(hitBaidu ?? "nil"))")
        }

        // 26. Fmt.menuRate 快速无桥接格式化与 Fmt.sliceRateHistory 二分切片一致性校验
        do {
            expect(Fmt.menuRate(0, unit: .bytesPerSec) == "0 B/s", "menuRate 0 B/s")
            expect(Fmt.menuRate(4500, unit: .bytesPerSec) == "4.5 KB/s", "menuRate 4.5 KB/s")
            expect(Fmt.menuRate(9940, unit: .bytesPerSec) == "9.9 KB/s", "menuRate 9.9 KB/s")
            expect(Fmt.menuRate(9950, unit: .bytesPerSec) == "10 KB/s", "menuRate 10 KB/s")
            expect(Fmt.menuRate(999_500, unit: .bytesPerSec) == "1.0 MB/s", "menuRate 1.0 MB/s")
            expect(Fmt.menuRate(200_000_000, unit: .bytesPerSec) == "200 MB/s", "menuRate 200 MB/s")
            expect(Fmt.menuRate(125_000, unit: .bitsPerSec) == "1.0 Mbps", "menuRate 1.0 Mbps")
            expect(Fmt.menuRate(125_000_000, unit: .bitsPerSec) == "1.00 Gbps", "menuRate 1.00 Gbps")

            let base = Date(timeIntervalSince1970: 1_700_000_000)
            let pts = (0..<100).map { i in
                RatePoint(
                    timestampMs: (1_700_000_000 + i) * 1000,
                    date: base.addingTimeInterval(TimeInterval(i)),
                    totalUpRate: Double(i),
                    totalDownRate: Double(i),
                    wanUpRate: Double(i),
                    wanDownRate: Double(i),
                    lanUpRate: 0,
                    lanDownRate: 0
                )
            }
            let sliced = Fmt.sliceRateHistory(pts, since: base.addingTimeInterval(42))
            expect(sliced.count == 58 && sliced.first?.totalUpRate == 42, "sliceRateHistory binary search must match exact cutoff")
            expect(Fmt.sliceRateHistory(pts, since: base.addingTimeInterval(200)).isEmpty, "sliceRateHistory after end must be empty")
            expect(Fmt.sliceRateHistory(pts, since: base.addingTimeInterval(-10)).count == 100, "sliceRateHistory before start must return all")
        }

        // 27. 新增 6 项智能场景提醒设置 Codable 兼容与默认开启校验
        do {
            let legacyJSON = "{}".data(using: .utf8)!
            let decoded = try JSONDecoder().decode(AppSettingsData.self, from: legacyJSON)
            expect(decoded.alertIdleSummaryEnabled, "alertIdleSummaryEnabled defaults to true")
            expect(decoded.alertLargeTransferDoneEnabled, "alertLargeTransferDoneEnabled defaults to true")
            expect(decoded.alertAIRouteDriftEnabled, "alertAIRouteDriftEnabled defaults to true")
            expect(decoded.alertNewPublicWifiEnabled, "alertNewPublicWifiEnabled defaults to true")
            expect(decoded.alertNewProcessHeavyTrafficEnabled, "alertNewProcessHeavyTrafficEnabled defaults to true")
            expect(decoded.alertNetworkRecoveryEnabled, "alertNetworkRecoveryEnabled defaults to true")
            expect(decoded.pinnedMonitorDomains.isEmpty, "pinnedMonitorDomains defaults to empty")
        } catch {
            expect(false, "AppSettingsData legacy decode failed: \(error)")
        }

        // 28. 单站点分时监控查询：支持精确域名与子域名聚合 + 关联应用拆分
        do {
            let siteDBURL = tmpDir.appendingPathComponent("nm_site_mon_\(ProcessInfo.processInfo.processIdentifier).sqlite")
            defer {
                try? FileManager.default.removeItem(at: siteDBURL)
                try? FileManager.default.removeItem(atPath: siteDBURL.path + "-wal")
                try? FileManager.default.removeItem(atPath: siteDBURL.path + "-shm")
            }
            let sdb = Database(customURL: siteDBURL)
            let nowTs = Int(Date().timeIntervalSince1970)
            let curHr = (nowTs / 3600) * 3600
            let prevHr = curHr - 3600
            var destHours: [Database.HourLocKey: [String: Database.DestinationDeltaRecord]] = [:]
            destHours[Database.HourLocKey(hourTs: prevHr, locationId: "default")] = [
                "play.googleapis.com|agy": Database.DestinationDeltaRecord(
                    destKey: "play.googleapis.com", serviceName: "Google", isProxied: false,
                    appProcess: "agy", bundleId: "", wanUp: 100_000_000, wanDown: 200_000, seenTs: prevHr + 10
                )
            ]
            destHours[Database.HourLocKey(hourTs: curHr, locationId: "default")] = [
                "play.googleapis.com|agy": Database.DestinationDeltaRecord(
                    destKey: "play.googleapis.com", serviceName: "Google", isProxied: false,
                    appProcess: "agy", bundleId: "", wanUp: 250_000_000, wanDown: 500_000, seenTs: curHr + 10
                ),
                "aicode.googleapis.com|codex": Database.DestinationDeltaRecord(
                    destKey: "aicode.googleapis.com", serviceName: "Google", isProxied: false,
                    appProcess: "codex", bundleId: "", wanUp: 1_000_000, wanDown: 4_000_000, seenTs: curHr + 20
                )
            ]
            _ = sdb.flushBatch(
                minutes: [:],
                hours: [:],
                procHours: [:],
                destHours: destHours,
                bootTime: 1000,
                ifLast: [:],
                lastLocationId: "default"
            )

            let (gotPts, gotApps): ([DestinationHourlyPoint], [DestinationAppSlice]) = await withCheckedContinuation { done in
                sdb.queryDestinationHourlySeriesAsync(
                    domainPattern: "play.googleapis.com",
                    from: prevHr,
                    to: curHr + 3600,
                    locationFilter: .allLocations
                ) { pts, apps in done.resume(returning: (pts, apps)) }
            }
            let totalSiteUp = gotPts.reduce(UInt64(0)) { $0 &+ $1.wanUp }
            expect(totalSiteUp == 350_000_000, "queryDestinationHourlySeriesAsync must sum exact domain hours (got \(totalSiteUp))")
            expect(gotApps.count == 1 && gotApps.first?.process == "agy", "queryDestinationHourlySeriesAsync must list associated apps")
        }
    }

    // 25. Codex P1/P2 回归断言（#3、#6、#8、#21）
    do {
        // #21: 批量输入清洗与私网/非法域名拦截
        let parsed = IPTargetParser.parseBatchTargets(from: "127.0.0.1\n10.1.2.3\n192.168.1.1\na..test\n1.1.1.1\nhttps://openai.com:443/v1\n8.8.8.8:8080:user:pass")
        expect(parsed == ["1.1.1.1", "openai.com", "8.8.8.8"], "IPTargetParser must reject private/loopback/invalid domains and strip credentials (got \(parsed))")
        expect(!IPTargetParser.isPublicRoutableIP("100.64.0.1"), "CGNAT 100.64.0.1 must not be public routable")
        expect(IPTargetParser.isPublicRoutableIP("1.1.1.1"), "1.1.1.1 must be public routable")

        // #3: Mihomo 无连字符规则类型、缺失子组与精确 UDP 3478 校验
        let orderedRules: [[String: Any]] = [
            ["type": "DomainSuffix", "payload": "claude.ai", "proxy": "DIRECT"],
            ["type": "Match", "payload": "", "proxy": "Proxy"]
        ]
        let hit = AICLIEnvironmentAuditor.firstMatchingRuleProxy(forDomain: "claude.ai", inOrderedRules: orderedRules)
        expect(hit == "DIRECT", "Mihomo DomainSuffix must match before Match (got \(hit ?? "nil"))")

        let missingSubMap: [String: Any] = [
            "AI": ["type": "Selector", "all": ["MissingChild"]]
        ]
        expect(
            AICLIEnvironmentAuditor.groupCanReachDirect(groupName: "AI", proxiesMap: missingSubMap, visited: []) == .unknown,
            "Missing child group must resolve to .unknown, never .cleanNoDirect"
        )

        let tcpOnlyAndWrongPort: [[String: Any]] = [
            ["type": "AND", "payload": "((NETWORK,TCP),(DST-PORT,3478))", "proxy": "REJECT"],
            ["type": "AND", "payload": "((NETWORK,UDP),(DST-PORT,13478))", "proxy": "REJECT"],
            ["type": "Match", "payload": "", "proxy": "Proxy"]
        ]
        expect(
            !AICLIEnvironmentAuditor.isPortRejectedInOrderedRules(port: "3478", orderedRules: tcpOnlyAndWrongPort),
            "TCP-only 3478 and UDP 13478 must NOT count as rejecting UDP 3478"
        )
        let exactUDP3478: [[String: Any]] = [
            ["type": "AND", "payload": "((NETWORK,UDP),(DST-PORT,3478))", "proxy": "REJECT"]
        ]
        expect(
            AICLIEnvironmentAuditor.isPortRejectedInOrderedRules(port: "3478", orderedRules: exactUDP3478),
            "Exact UDP 3478 REJECT rule must be recognized"
        )

        // #6: YAML 注入兼容 rules: [] # keep 与顶格序列
        let yamlInlineComment = "rules: [] # keep\n"
        let out1 = MihomoControllerClient.injectAntiBanConfigIntoYAML(
            yaml: yamlInlineComment,
            isMergeFile: false,
            groupName: "AI-Clean",
            createDedicatedCleanGroup: false
        )
        expect(!out1.contains("rules: [] # keep"), "Inline empty rules with comment must be expanded to block sequence")
        expect(out1.contains("rules:\n  \(MihomoControllerClient.repairRuleMarkerBegin)"), "Expanded rules block must have valid YAML header")

        let yamlZeroIndent = "rules:\n- MATCH,DIRECT\n"
        let out2 = MihomoControllerClient.injectAntiBanConfigIntoYAML(
            yaml: yamlZeroIndent,
            isMergeFile: false,
            groupName: "AI-Clean",
            createDedicatedCleanGroup: false
        )
        expect(out2.contains("\n- \"DOMAIN-SUFFIX,openai.com,AI-Clean\""), "Zero-indent rules sequence must preserve 0-space indentation")

        // #8: Hosts 托管标记不完整必须返回 nil 中止写入
        let brokenHosts = "127.0.0.1 localhost\n# === NetMeter Hosts Managed Start ===\n10.0.0.1 user.local\n"
        expect(
            NetworkControlService.stripManagedHostsBlockSafely(from: brokenHosts) == nil,
            "Hosts file missing End marker must abort (return nil) instead of deleting user entries"
        )
        let validHosts = "127.0.0.1 localhost\n# === NetMeter Hosts Managed Start ===\n1.2.3.4 managed.test\n# === NetMeter Hosts Managed End ===\n10.0.0.2 keep.local"
        let stripped = NetworkControlService.stripManagedHostsBlockSafely(from: validHosts)
        expect(stripped?.contains("keep.local") == true && stripped?.contains("managed.test") == false, "Valid Hosts markers must strip only managed block and preserve user entries")

        // 26. Codex 复查回归断言（#2、#3、#6、#21 边界用例）
        // #2: ipapi.is 空 JSON `{}` / error 字段 / 缺核心字段必须返回 nil
        expect(IPBatchAndGeoEngine.parseIPAPIIsJSON([:], expectedIP: "1.1.1.1") == nil, "Empty ipapi.is JSON {} must be rejected as nil")
        expect(IPBatchAndGeoEngine.parseIPAPIIsJSON(["ip": "1.1.1.1", "error": "rate limit"], expectedIP: "1.1.1.1") == nil, "ipapi.is error payload must be rejected as nil")
        expect(IPBatchAndGeoEngine.parseIPAPIIsJSON(["ip": "1.1.1.1"], expectedIP: "1.1.1.1") == nil, "ipapi.is payload missing asn/company/location must be rejected as nil")
        expect(IPBatchAndGeoEngine.parseIPAPIIsJSON(["ip": "1.1.1.1", "asn": ["asn": 13335, "org": "Cloudflare"]], expectedIP: "1.1.1.1") != nil, "Valid ipapi.is payload must parse cleanly")

        // #3: 带域名限定条件的 UDP 3478 REJECT 不能算全局封禁
        let domainScopedUDP3478: [[String: Any]] = [
            ["type": "AND", "payload": "((NETWORK,UDP),(DST-PORT,3478),(DOMAIN-SUFFIX,example.com))", "proxy": "REJECT"]
        ]
        expect(
            !AICLIEnvironmentAuditor.isPortRejectedInOrderedRules(port: "3478", orderedRules: domainScopedUDP3478),
            "Domain-scoped UDP 3478 REJECT must NOT count as global WebRTC STUN block"
        )

        // #6: 多行流式序列 `rules: [\n  "MATCH,DIRECT"\n]` 必须展开为合法块级序列
        let yamlMultilineFlow = "rules: [\n  \"MATCH,DIRECT\"\n]\n"
        let outMultiline = MihomoControllerClient.injectAntiBanConfigIntoYAML(
            yaml: yamlMultilineFlow,
            isMergeFile: false,
            groupName: "AI-Clean",
            createDedicatedCleanGroup: false
        )
        expect(!outMultiline.contains("rules: ["), "Multiline flow sequence header must be expanded")
        expect(!outMultiline.contains("\n]\n") && !outMultiline.hasSuffix("]"), "Multiline flow sequence closing bracket must be removed")
        expect(outMultiline.contains("MATCH,DIRECT"), "Existing item inside multiline flow sequence must be preserved")

        // #21: IPv4-mapped IPv6 / Fake-IP 198.18.0.0/15 / TEST-NET / 2001:db8::/32 必须被拦截
        expect(!IPTargetParser.isPublicRoutableIP("::ffff:127.0.0.1"), "IPv4-mapped loopback ::ffff:127.0.0.1 must not be public routable")
        expect(!IPTargetParser.isPublicRoutableIP("198.18.0.1"), "Clash Fake-IP 198.18.0.1 must not be public routable")
        expect(!IPTargetParser.isPublicRoutableIP("192.0.2.4"), "TEST-NET-1 192.0.2.4 must not be public routable")
        expect(!IPTargetParser.isPublicRoutableIP("2001:db8::1"), "IPv6 doc prefix 2001:db8::1 must not be public routable")

        // 27. AI 护航第一批核心逻辑回归断言（诊断分类 / 分段指标复用 / Statuspage 解析 / 基线 Diff / 脱敏摘要）
        // 27a. Claude Code 网页端与 CLI 自定义主机并行独立测试，且剥离 URL 凭据与查询参数
        let claudeSpecs = AIGuardDiagnosisService.buildProbeSpecs(
            preset: .claudeCode,
            configuredCLIBaseURL: "https://user:secret@relay.example.com:8443/v1?api_key=sk-123",
            customInput: ""
        )
        expect(claudeSpecs.count == 2 && claudeSpecs[0].id == "claude_web" && claudeSpecs[1].id == "claude_cli_custom", "Claude Code with custom BASE_URL must probe web and CLI host independently")
        expect(!claudeSpecs[1].url.contains("secret") && !claudeSpecs[1].url.contains("sk-123"), "Normalized probe URL must strip user:pass and query params (got \(claudeSpecs[1].url))")

        // 27b. 连接复用与缺失阶段不得填 0 ms
        let reusedMetrics = AIDiagnosisPhaseMetrics(dnsMs: nil, tcpMs: nil, tlsMs: nil, ttfbMs: 120, totalMs: 135, isReusedConnection: true)
        expect(reusedMetrics.formattedStage(reusedMetrics.dnsMs, isConnectionStage: true) == "已复用", "Reused connection stage must show 已复用 instead of 0 ms")
        let missingMetrics = AIDiagnosisPhaseMetrics(dnsMs: nil, tcpMs: nil, tlsMs: nil, ttfbMs: nil, totalMs: 250, isReusedConnection: false)
        expect(missingMetrics.formattedStage(missingMetrics.tlsMs, isConnectionStage: true) == "未测" && !missingMetrics.hasPrecisePhaseMetrics, "Missing metrics must show 未测 and mark hasPrecisePhaseMetrics = false")

        // 27c. HTTP 与传输层诚实边界分类
        let c401 = AIGuardDiagnosisService.classifyHTTPOutcome(statusCode: 401, bodySnippetLowercased: "", retryAfterSeconds: nil)
        expect(c401.outcome == .gatewayRespondedUnauth && c401.outcome.isHealthyForRecovery, "Unauthenticated 401 must be treated as gateway reachable without claiming auth passed")
        let c429 = AIGuardDiagnosisService.classifyHTTPOutcome(statusCode: 429, bodySnippetLowercased: "", retryAfterSeconds: 45)
        expect(c429.outcome == .rateLimitedOrQuota && c429.explanation.contains("45 秒"), "429 must surface Retry-After and avoid equating directly to subscription exhaustion")
        let dnsErr = AIGuardDiagnosisService.classifyTransportError(URLError(.cannotFindHost))
        expect(dnsErr.outcome == .dnsFailed, "URLError.cannotFindHost must map to .dnsFailed")
        let tlsErr = AIGuardDiagnosisService.classifyTransportError(URLError(.serverCertificateUntrusted))
        expect(tlsErr.outcome == .tlsOrCertFailed, "URLError.serverCertificateUntrusted must map to .tlsOrCertFailed")

        // 27d. Statuspage JSON 解析（提取受影响非 operational 组件）
        let sampleStatusJSON = """
        {"page":{"updated_at":"2026-12-14T12:00:00Z"},"status":{"indicator":"minor","description":"Partial System Outage"},"components":[{"id":"c1","name":"API","status":"degraded_performance"},{"id":"c2","name":"Web","status":"operational"}]}
        """.data(using: .utf8)!
        let parsedStatus = AIGuardDiagnosisService.parseStatuspageJSON(sampleStatusJSON, id: "claude", providerName: "Claude", pageURL: "https://status.claude.com/")
        expect(parsedStatus?.indicator == "minor" && parsedStatus?.affectedComponents.count == 1 && parsedStatus?.affectedComponents.first?.name == "API", "Statuspage parser must capture only non-operational components")

        // 27e. 基线 Diff 仅返回变化项
        let baseSnap = AIGoodBaselineSnapshot(
            preset: .claudeCode, locationId: "home", locationName: "Home Wi-Fi", savedAt: Date(),
            physicalInterface: "en0", dnsSummary: "1.1.1.1", proxyModeSummary: "TUN 虚拟网卡接管",
            tunActive: true, configuredHost: "api.anthropic.com", exitRegion: "日本", exitMaskedIP: "203.0.*.*",
            dnsMs: 12, tlsMs: 45, ttfbMs: 180, totalMs: 220
        )
        let curRun = AIDiagnosisRunSnapshot(
            preset: .claudeCode, sampledAt: Date(), networkGeneration: 2,
            locationId: "home", locationName: "Home Wi-Fi", physicalInterface: "en0",
            dnsSummary: "1.1.1.1", proxyModeSummary: "未检测到活跃代理", tunActive: false,
            configuredCLIHost: "api.anthropic.com", exitRegion: "新加坡", exitMaskedIP: "198.51.*.*",
            endpoints: []
        )
        let diffs = AIGuardDiagnosisService.computeBaselineDiff(baseline: baseSnap, current: curRun)
        expect(diffs.map(\.id) == ["proxy", "exit_region"], "Baseline diff must highlight only changed fields (got \(diffs.map(\.id)))")

        // 27f. 导出摘要脱敏：移除完整 IPv4、MAC、/Users/<user>、URL 凭据与 query
        let rawSensitive = "IP 203.0.113.42 MAC aa:bb:cc:dd:ee:ff path /Users/sue/.claude/settings.json url https://bob:pw@api.test.com/v1?token=abc"
        let sanitized = AIGuardDiagnosisService.sanitizeText(rawSensitive)
        expect(!sanitized.contains("203.0.113.42") && !sanitized.contains("aa:bb:cc:dd:ee:ff") && !sanitized.contains("/Users/sue") && !sanitized.contains("pw@") && !sanitized.contains("token=abc"), "sanitizeText must strip full IP, MAC, home path, credentials, and query params (got \(sanitized))")

        // 28. 本地 AI 用量与 5 小时窗口统计回归断言（Claude JSONL 去重 / Codex 解析 / 缓存命中率 / 5h 窗口倒计时）
        let isoNow = ISO8601DateFormatter()
        // 用量按本地自然日和整点统计。固定本地 12:15、12:20 请求和 13:30 观测时刻，
        // 避免固定 UTC 时间在部分时区跨日，或让 5 小时窗口恰好只剩 3 小时。
        let localNoon = Calendar(identifier: .gregorian).date(
            from: DateComponents(year: 2026, month: 12, day: 14, hour: 12)
        )!
        func usageTimestamp(_ minutes: Int, _ seconds: Int = 0) -> String {
            isoNow.string(from: localNoon.addingTimeInterval(TimeInterval(minutes * 60 + seconds)))
        }
        let fixedNow = localNoon.addingTimeInterval(90 * 60)
        let claudeSample = """
        {"timestamp":"\(usageTimestamp(15))","cwd":"/Users/sue/Developer/NetMeter","requestId":"req_1","message":{"id":"msg_1","model":"claude-sonnet-4-5-20250929","usage":{"input_tokens":1000,"output_tokens":500,"cache_creation_input_tokens":200,"cache_read_input_tokens":8000}}}
        {"timestamp":"\(usageTimestamp(15, 1))","cwd":"/Users/sue/Developer/NetMeter","requestId":"req_1","message":{"id":"msg_1","model":"claude-sonnet-4-5-20250929","usage":{"input_tokens":1000,"output_tokens":500,"cache_creation_input_tokens":200,"cache_read_input_tokens":8000}}}
        """
        let claudeRecs = AIUsageTelemetryService.parseClaudeJSONLText(claudeSample, fallbackProjectAlias: "fallback")
        expect(claudeRecs.count == 2 && claudeRecs[0].dedupeKey == claudeRecs[1].dedupeKey, "Duplicate Claude requestId+msgId must produce identical dedupeKey")
        expect(claudeRecs[0].projectAlias == "NetMeter" && !claudeRecs[0].projectAlias.contains("Users"), "Project alias must only keep folder basename")

        let codexSample = """
        {"timestamp":"\(usageTimestamp(20))","type":"session_meta","payload":{"cwd":"/Users/sue/Developer/BlogSite"}}
        {"timestamp":"\(usageTimestamp(20, 1))","type":"turn_context","payload":{"model":"gpt-5-codex"}}
        {"timestamp":"\(usageTimestamp(20, 5))","type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":5000,"cached_input_tokens":4000,"output_tokens":600}}}}
        """
        let codexRecs = AIUsageTelemetryService.parseCodexJSONLText(codexSample, sessionFallbackId: "s1")
        expect(codexRecs.count == 1 && codexRecs[0].projectAlias == "BlogSite" && codexRecs[0].cacheReadTokens == 4000 && codexRecs[0].inputTokens == 1000, "Codex parser must split cached_input_tokens cleanly (got \(codexRecs))")

        let mergedUsage = AIUsageTelemetryService.aggregateSnapshot(
            records: [claudeRecs[0], codexRecs[0]],
            scannedFileCount: 2,
            detectedTools: [.claudeCode, .codex],
            now: fixedNow
        )
        expect(mergedUsage.todayRequests == 2 && mergedUsage.todayTokens == 15300, "Aggregated today tokens must equal 9700 + 5600 = 15300 (got \(mergedUsage.todayTokens))")
        expect(mergedUsage.cacheHitRate > 0.80, "Cache hit rate must reflect high cache read ratio (got \(mergedUsage.cacheHitRate))")
        expect(mergedUsage.fiveHourBlock.isActive && mergedUsage.fiveHourBlock.remainingSeconds > 3 * 3600, "Active 5-hour block must report remaining countdown > 3h")

        // 28b. Gemini CLI & OpenCode 解析 + Grok 诊断预设
        let geminiJSON = """
        {"sessionId":"g1","messages":[{"id":"m1","timestamp":"2026-12-14T12:30:00Z","model":"gemini-2.5-pro","tokens":{"input":3000,"cached":2000,"output":400,"thoughts":100}}]}
        """.data(using: .utf8)!
        let geminiRecs = AIUsageTelemetryService.parseGeminiSessionJSONData(geminiJSON, fallbackProjectAlias: "NetMeter")
        expect(geminiRecs.count == 1 && geminiRecs[0].tool == .antigravity && geminiRecs[0].inputTokens == 1000 && geminiRecs[0].cacheReadTokens == 2000 && geminiRecs[0].outputTokens == 500, "Legacy Gemini session parser must fold into .antigravity and split cached & thoughts")

        let openCodeJSON = """
        {"id":"oc1","modelID":"claude-sonnet-4-5","path":{"cwd":"/Users/sue/Developer/SideProj"},"time":{"created":1797251400000},"tokens":{"input":800,"output":200,"cache":{"read":1500,"write":100}}}
        """.data(using: .utf8)!
        let openCodeRecs = AIUsageTelemetryService.parseOpenCodeMessageJSONData(openCodeJSON)
        expect(openCodeRecs.count == 1 && openCodeRecs[0].tool == .openCode && openCodeRecs[0].projectAlias == "SideProj" && openCodeRecs[0].cacheReadTokens == 1500, "OpenCode parser must extract project alias and cache tokens")

        let grokSpecs = AIGuardDiagnosisService.buildProbeSpecs(preset: .grok, configuredCLIBaseURL: nil, customInput: "")
        expect(grokSpecs.count == 2 && grokSpecs[0].id == "grok_web" && grokSpecs[1].id == "xai_api", "Grok diagnosis preset must probe grok.com and api.x.ai independently")

        // 28c. Antigravity transcript.jsonl & Grok CLI 日志解析
        let agySample = """
        {"step_index":851,"created_at":"2026-12-14T14:05:42Z","model":"gemini-4-neon-medium","input_tokens":2192,"cache_read_tokens":173720,"output_tokens":159,"content":"secret ignored"}
        {"step_index":852,"created_at":"2026-12-14T14:05:43Z","content":"user text without tokens"}
        """
        let agyRecs = AIUsageTelemetryService.parseAntigravityTranscriptText(agySample, conversationShortId: "097a6cd0")
        expect(agyRecs.count == 1 && agyRecs[0].tool == .antigravity && agyRecs[0].inputTokens == 2192 && agyRecs[0].cacheReadTokens == 173720 && agyRecs[0].outputTokens == 159, "Antigravity parser must extract exact token metrics and skip non-usage lines")

        let grokSample = """
        {"timestamp":"2026-12-14T14:08:00Z","model":"grok-3","cwd":"/Users/sue/Developer/NetMeter","usage":{"prompt_tokens":4000,"completion_tokens":500,"prompt_tokens_details":{"cached_tokens":3000}}}
        """
        let grokRecs = AIUsageTelemetryService.parseGrokLogText(grokSample, fileId: "g1")
        expect(grokRecs.count == 1 && grokRecs[0].tool == .grok && grokRecs[0].inputTokens == 1000 && grokRecs[0].cacheReadTokens == 3000 && grokRecs[0].outputTokens == 500, "Grok parser must split cached prompt tokens cleanly")

        // 28d. Grok CLI updates.jsonl turn_completed (modelUsage + costUsdTicks) 与 Antigravity 会话标题 + 缓存省钱估算
        let grokTurnSample = """
        {"timestamp":"2026-12-14T14:09:00Z","method":"_x.ai/session/update","params":{"sessionId":"s_grok","update":{"sessionUpdate":"turn_completed","prompt_id":"p1","usage":{"modelUsage":{"grok-4.7-build":{"inputTokens":1182303,"outputTokens":10616,"cachedReadTokens":1098624,"cacheCreationTokens":0,"costUsdTicks":7803660000}}}}}}
        """
        let grokTurnRecs = AIUsageTelemetryService.parseGrokLogText(grokTurnSample, fileId: "s_grok", defaultProjectAlias: "NetMeter · 修复样式")
        expect(grokTurnRecs.count == 1 && grokTurnRecs[0].model == "grok-4.7-build" && grokTurnRecs[0].cacheReadTokens == 1098624 && abs(grokTurnRecs[0].costUSD - 0.780366) < 0.0001, "Grok turn_completed parser must extract modelUsage and exact costUsdTicks (got \(grokTurnRecs))")

        let agyTitled = AIUsageTelemetryService.parseAntigravityTranscriptText(agySample, conversationShortId: "097a6cd0", displayTitle: "NetMeter · 液态玻璃状态栏")
        expect(agyTitled.first?.projectAlias == "NetMeter · 液态玻璃状态栏", "Antigravity record must preserve real conversation title")
        let savedSnap = AIUsageTelemetryService.aggregateSnapshot(records: agyTitled, scannedFileCount: 1, detectedTools: [.antigravity], now: isoNow.date(from: "2026-12-14T14:10:00Z")!)
        expect(savedSnap.todayCacheSavedUSD > 0.10, "Cache savings USD must be computed for cached tokens (got \(savedSnap.todayCacheSavedUSD))")

        // 28e. 多区间（14 天 / 30 天）序列长度 + 不同 Agent 独立 7 天滚动窗口倒计时必须不同
        let snap14 = AIUsageTelemetryService.aggregateSnapshot(records: agyTitled, scannedFileCount: 1, detectedTools: [.antigravity], rangeDays: 14, now: isoNow.date(from: "2026-12-14T14:10:00Z")!)
        let snap30 = AIUsageTelemetryService.aggregateSnapshot(records: agyTitled, scannedFileCount: 1, detectedTools: [.antigravity], rangeDays: 30, now: isoNow.date(from: "2026-12-14T14:10:00Z")!)
        expect(snap14.dailySeries.count == 14 && snap30.dailySeries.count == 30, "Daily series must match selected rangeDays 14/30")
        let recEarlier = AIUsageRecord(
            dedupeKey: "early", tool: .codex, timestamp: isoNow.date(from: "2026-12-10T08:00:00Z")!,
            model: "gpt-5-codex", projectAlias: "ProjA", inputTokens: 100, outputTokens: 50, cacheWriteTokens: 0, cacheReadTokens: 0, costUSD: 0.01
        )
        let w7Codex = AIUsageTelemetryService.computeSevenDayWindow(records: [recEarlier], now: isoNow.date(from: "2026-12-14T14:10:00Z")!)
        let w7Agy = AIUsageTelemetryService.computeSevenDayWindow(records: agyTitled, now: isoNow.date(from: "2026-12-14T14:10:00Z")!)
        expect(w7Codex.isActive && w7Agy.isActive && abs(w7Agy.remainingSeconds - w7Codex.remainingSeconds) > 3 * 86_400, "Per-Agent 7-day rolling countdown must differ based on each Agent's own start time")

        // 29. 全链路检测准确性审计回归断言
        // 29a. Codex 重复发出相同 total_token_usage 时不得双倍计费
        let codexDupSample = """
        {"timestamp":"2026-12-14T12:20:01Z","type":"turn_context","payload":{"model":"gpt-5-codex"}}
        {"timestamp":"2026-12-14T12:20:05Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":5000,"cached_input_tokens":4000,"output_tokens":600},"last_token_usage":{"input_tokens":5000,"cached_input_tokens":4000,"output_tokens":600}}}}
        {"timestamp":"2026-12-14T12:20:06Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":5000,"cached_input_tokens":4000,"output_tokens":600},"last_token_usage":{"input_tokens":5000,"cached_input_tokens":4000,"output_tokens":600}}}}
        """
        let codexDeduped = AIUsageTelemetryService.parseCodexJSONLText(codexDupSample, sessionFallbackId: "s_dup")
        expect(codexDeduped.count == 1 && codexDeduped[0].totalTokens == 5600, "Repeated Codex token_count with unchanged total_token_usage must not double-count (got \(codexDeduped.count))")

        // 29b. classifyDualISP 不得把 business/education/空类型误判成机房 (.datacenter)
        var bizPayload = IPBatchAndGeoEngine.IPAPIIsPayload()
        bizPayload.asnType = "business"
        bizPayload.companyType = "business"
        expect(IPBatchAndGeoEngine.classifyDualISP(from: bizPayload) == .unknown, "Business ASN/company must not be misclassified as datacenter")

        // 29c. sanitizeText 必须脱敏 IPv6 与 URL #fragment
        let v6Sensitive = "v6 2400:3200:baba::1 url https://api.test.com/v1#secret_frag"
        let v6Sanitized = AIGuardDiagnosisService.sanitizeText(v6Sensitive)
        expect(!v6Sanitized.contains("2400:3200:baba::1") && !v6Sanitized.contains("secret_frag"), "sanitizeText must redact IPv6 and #fragment (got \(v6Sanitized))")

        // 29d. 进程识别：拒绝 vim 打开 .app/Contents/MacOS 参数污染，且识别 grok-* 与 opencode
        expect(AIGuardService.classifyAIProcessCommand("vim /Applications/Claude.app/Contents/MacOS/Claude") == nil, "vim editing Claude binary path must not be classified as Claude Desktop")
        expect(AIGuardService.classifyAIProcessCommand("/usr/local/bin/grok-1.0.106-ma --chat")?.displayName == "Grok CLI", "Versioned grok-* binary must be classified as Grok CLI")
        expect(AIGuardService.classifyAIProcessCommand("/opt/homebrew/bin/opencode")?.displayName == "OpenCode CLI", "opencode binary must be classified as OpenCode CLI")

        // 29e. Codex 交叉审计回归：空 location {} 必须拒收、分流核验 AI 平台对齐 8 项且 Gemini/Discord 不再用 404/403 端点
        expect(IPBatchAndGeoEngine.parseIPAPIIsJSON(["ip": "1.1.1.1", "location": [:]], expectedIP: "1.1.1.1") == nil, "ipapi.is payload with empty location {} and no asn/company must be rejected")
        let aiSplitItems = IPPrivacyAuditService.defaultSplitTargets.filter { $0.category == .aiServices }
        expect(aiSplitItems.count == 8, "AI split targets must align with 8 mainstream AI platforms (got \(aiSplitItems.count))")
        let geminiSplit = IPPrivacyAuditService.defaultSplitTargets.first(where: { $0.id == "ai_gemini" })
        let discordSplit = IPPrivacyAuditService.defaultSplitTargets.first(where: { $0.id == "gl_discord" })
        expect(geminiSplit?.urlString == "https://gemini.google.com/", "Gemini split target must not use 404 /favicon.ico")
        expect(discordSplit?.urlString == "https://discord.com/api/v10/gateway", "Discord split target must not use 403 /cdn-cgi/trace")

        // 30. 通用跨 Agent 用量分析：多序列聚合、5h/7d 历史周期归因、工具/MCP 活动与隐私安全代码改动行数
        let claudeToolSample = """
        {"timestamp":"2026-12-14T10:10:00Z","cwd":"/Users/test/NetMeter","requestId":"r1","message":{"id":"m1","model":"claude-sonnet-4-5","content":[{"type":"tool_use","id":"tu1","name":"Edit","input":{"new_string":"line1\\nline2\\nline3"}},{"type":"tool_use","id":"tu2","name":"mcp__pencil__batch_design","input":{}}],"usage":{"input_tokens":1000,"output_tokens":300,"cache_read_input_tokens":2000}}}
        """
        let claudeOut = AIUsageTelemetryService.parseClaudeJSONLTextWithActivity(claudeToolSample)
        expect(claudeOut.records.count == 1 && claudeOut.events.count == 2, "Claude parser must extract both usage record and 2 tool_use events")
        expect(claudeOut.events[0].category == .fileEdit && claudeOut.events[0].editedLines == 3, "Claude Edit tool must count 3 edited lines")
        expect(claudeOut.events[1].category == .mcp && claudeOut.events[1].displayName.hasPrefix("MCP · "), "Claude MCP tool must be classified as .mcp")

        let codexToolSample = """
        {"timestamp":"2026-12-14T18:10:00Z","type":"session_meta","payload":{"cwd":"/Users/test/NetMeter"}}
        {"timestamp":"2026-12-14T18:10:01Z","type":"turn_context","payload":{"model":"gpt-5-codex"}}
        {"timestamp":"2026-12-14T18:10:05Z","type":"response_item","payload":{"type":"custom_tool_call","call_id":"c1","name":"apply_patch","input":"*** Begin Patch\\n+let a = 1\\n+let b = 2\\n-let old = 0\\n*** End Patch"}}
        {"timestamp":"2026-12-14T18:10:08Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":4000,"cached_input_tokens":1000,"output_tokens":500}}}}
        """
        let codexOut = AIUsageTelemetryService.parseCodexJSONLTextWithActivity(codexToolSample, sessionFallbackId: "cx1")
        expect(codexOut.records.count == 1 && codexOut.events.count == 1, "Codex parser must extract usage and custom_tool_call event")
        expect(codexOut.events[0].category == .fileEdit && codexOut.events[0].editedLines == 3, "Codex apply_patch must count 3 +/- diff lines")

        let agyToolSample = """
        {"created_at":"2026-12-14T18:20:00Z","step_index":1,"model":"gemini-3-pro","input_tokens":800,"output_tokens":200,"tool_calls":[{"name":"run_command","arguments":"{}"}]}
        """
        let agyOut = AIUsageTelemetryService.parseAntigravityTranscriptTextWithActivity(agyToolSample, conversationShortId: "ag1")
        expect(agyOut.records.count == 1 && agyOut.events.count == 1 && agyOut.events[0].category == .terminal, "Antigravity parser must extract tool_calls and classify run_command as .terminal")

        let universalSnap = AIUsageTelemetryService.aggregateSnapshot(
            records: claudeOut.records + codexOut.records + agyOut.records,
            toolEvents: claudeOut.events + codexOut.events + agyOut.events,
            scannedFileCount: 3,
            detectedTools: [.antigravity, .claudeCode, .codex],
            rangeDays: 7,
            now: isoNow.date(from: "2026-12-14T19:00:00Z")!
        )
        expect(universalSnap.modelSeries.count == 3 && universalSnap.toolSeries.count == 3, "Universal snapshot must build multi-series for 3 models and 3 tools")
        expect(universalSnap.fiveHourHistory.count == 2, "Records at 10:10 and 18:10/18:20 must split into 2 distinct 5-hour historical windows (got \(universalSnap.fiveHourHistory.count))")
        expect(universalSnap.fiveHourHistory.first?.isCurrent == true && universalSnap.fiveHourHistory.first?.byTool.count == 2, "Current 5h window must contain both Codex and Antigravity breakdown rows")
        expect(universalSnap.sevenDayHistory.count == 1 && universalSnap.sevenDayHistory[0].byTool.count == 3, "7-day window history must aggregate all 3 tools")
        expect(universalSnap.totalToolCalls == 4 && universalSnap.totalEditedLines == 6 && universalSnap.totalEditEvents == 2, "Universal tool activity and code output totals must match across all agents")
    }

    await DashboardAndAlertTests.run()
    await AIGateStateTests.run()
    await AIGateControllerTests.run()
    await AIGuardProxyTests.run()

    if failedAssertions == 0 {
        print("✅ All \(passedAssertions) assertions passed!")
    } else {
        fputs("❌ \(failedAssertions) assertions failed (\(passedAssertions) passed)\n", stderr)
        Darwin.exit(1)
    }
}

@main
enum NetMeterTestMain {
    @MainActor
    static func main() async {
        await runCoreRegressionSuite()
    }
}
