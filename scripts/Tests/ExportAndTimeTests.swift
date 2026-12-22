import Foundation

@MainActor
enum ExportAndTimeTests {
    static func run() async {
        print("Checking scoped exports and local hours (\(TimeZone.current.identifier))…")
        await localHours()
        do { try exports() } catch { expect(false, "Export failed: \(error)") }
    }

    private static func localHours() async {
        let db = testDatabase("hours")
        for (zone, month, day, expectedHours) in [
            ("Asia/Kathmandu", 1, 5, 24), ("Pacific/Chatham", 7, 5, 24), ("Asia/Kolkata", 1, 5, 24),
            ("America/St_Johns", 1, 5, 24), ("America/New_York", 3, 9, 23), ("America/New_York", 11, 2, 25),
            ("Australia/Lord_Howe", 4, 6, 25), ("Australia/Lord_Howe", 10, 5, 24)
        ] {
            var cal = Calendar(identifier: .gregorian)
            cal.timeZone = TimeZone(identifier: zone)!
            let date = cal.date(from: DateComponents(year: 2025, month: month, day: day, hour: 0, minute: 10))!
            let start = TimeBucket.startOfDay(date, calendar: cal)
            let end = TimeBucket.endOfDay(date, calendar: cal)
            let hours = TimeBucket.hoursInDay(date, calendar: cal)
            expect(TimeBucket.startOfHour(date, calendar: cal) == start, "\(zone) local midnight")
            expect(hours.count == expectedHours && hours.allSatisfy {
                let sample = Date(timeIntervalSince1970: Double(min(end - 1, $0.hourTs + 1801)))
                return TimeBucket.startOfHour(sample, calendar: cal) == $0.hourTs
            }, "every hour key must round-trip on \(zone) \(month)/\(day)")
            let extended = TimeBucket.hourStarts(from: start, to: end + 7200, calendar: cal)
            expect(extended.suffix(2) == [end, end + 3600], "re-align at the next midnight in \(zone)")
            let domain = "site\(start).example"
            let key = Database.HourLocKey(hourTs: start + 3600, locationId: "default")
            let row = Database.DestinationDeltaRecord(destKey: "www.\(domain)", serviceName: "", isProxied: false,
                appProcess: "Client", bundleId: "", wanUp: 12_345, wanDown: 54_321, seenTs: start + 3610)
            expect(db.flushBatch(minutes: [:], hours: [:], procHours: [:], destHours: [key: ["one": row]],
                                 bootTime: 1000, ifLast: [:]), "seed \(zone) destination")
            let (points, apps): ([DestinationHourlyPoint], [DestinationAppSlice]) = await withCheckedContinuation { done in
                db.queryDestinationHourlySeriesAsync(domainPattern: domain, from: start, to: end,
                    locationFilter: .allLocations, calendar: cal) { done.resume(returning: ($0, $1)) }
            }
            expect(points.map(\.hourTs) == hours.map(\.hourTs), "keep empty and repeated hours for \(zone)")
            expect(points.reduce(0) { $0 + $1.wanUp } == 12_345 && apps.first?.wanUp == 12_345,
                   "hourly and app uploads agree for \(zone)")
            expect(points.reduce(0) { $0 + $1.wanDown } == 54_321 && apps.first?.wanDown == 54_321,
                   "hourly and app downloads agree for \(zone)")
        }
    }

    private static func exports() throws {
        typealias Row = [String: Any]
        let db = testDatabase("export")
        let hour = TimeBucket.startOfHour()
        let ssid = "未连接-Guest(Test)-iPhone"
        let phoneID = "loc_\(ssid)"
        let rows: [(String, String, String, Bool, UInt64)] = [
            (phoneID, "热点 (\(ssid))", ssid, true, 100),
            ("phone-no-ssid", "热点 (GuestPhone)", "", true, 0),
            ("phone-full-width", "热点（GuestPhone）", "", true, 0),
            ("loc_unattributed_gap", "停机期间网卡续算", "", true, 900),
            ("office-a", "Office（Wired）", "", false, 20),
            ("office-b", "Office (Wired)", "", false, 30)
        ]
        for (id, name, label, isHotspot, amount) in rows {
            let loc = db.registerOrTouchLocation(DetectedNetworkLocation(
                locationId: id, suggestedName: name, ssid: label, gatewayIP: "", gatewayMAC: "",
                interfaceName: "en0", isHotspotLikely: isHotspot
            ))
            expect(loc.locationId == id, "location fixture must retain its ID")
            let key = Database.HourLocKey(hourTs: hour, locationId: id)
            let bucket = TrafficBucket(wanUp: amount, wanDown: 2 * amount, totalUp: amount, totalDown: 2 * amount)
            let proc = Database.ProcessDeltaRecord(process: "Example", bundleId: "", path: "",
                                                   wanUp: amount, wanDown: 2 * amount)
            expect(db.flushBatch(minutes: [:], hours: [key: bucket], procHours: [key: ["Example": proc]],
                                 bootTime: 1000, ifLast: [:]), "insert fixture")
            if name.contains("Guest") {
                expect(!loc.exportDisplayName(masked: true, canonical: true).contains("Guest"),
                       "PDF canonical names must mask embedded SSIDs before normalizing parentheses")
                expect(loc.exportDisplayName(masked: false) == name, "unmasked name unchanged")
            }
        }
        let scopes: [(LocationFilterSelection, Bool, Int, Int)] = [
            (.hotspotOnly, false, 100, 100), (.ispCountedOnly, false, 50, 50), (.single("office-a"), false, 50, 50),
            (.single(phoneID), false, 100, 100), (.hotspotOnly, true, 100, 1050), (.allLocations, false, 1050, 1050)
        ]
        for (scope, archive, summary, detail) in scopes {
            guard let data = TrafficExporter.generateFullJSON(db: db, locationFilter: scope, includeAllLocations: archive,
                                                              maskSensitiveInfo: true),
                  let payload = try JSONSerialization.jsonObject(with: data) as? Row else {
                expect(false, "JSON must encode")
                continue
            }
            for (group, amount) in [("dailySummary", summary), ("appDailyBreakdown", summary),
                                    ("allLocationsDailySummary", detail), ("allLocationsAppDailyBreakdown", detail),
                                    ("locations", detail)] {
                let records = payload[group] as? [Row] ?? []
                let up = records.reduce(0) { $0 + ($1["wanUploadBytes"] as? Int ?? 0) }
                let down = records.reduce(0) { $0 + ($1["wanDownloadBytes"] as? Int ?? 0) }
                expect(up == amount && down == 2 * amount, "\(scope) \(group) up/down: \(up)/\(down)")
            }
            let text = String(decoding: data, as: UTF8.self)
            expect(payload["privacyMasked"] as? Bool == true && !text.contains("Guest"),
                   "no raw SSID in any field, including the filter key")
            if let desc = payload["locationScopeDescription"] as? String {
                if scope == .hotspotOnly {
                    expect(desc == "仅手机热点", "preset hotspot scope description must not be mangled by SSID masking")
                } else if scope == .ispCountedOnly {
                    expect(desc.contains("仅固定宽带"), "preset ISP scope description must not be mangled by SSID masking")
                } else if scope == .allLocations {
                    expect(desc.contains("全部网络"), "preset all-locations scope description must not be mangled")
                }
            }
            if !archive && scope != .allLocations {
                expect(!text.contains("loc_unattributed_gap"), "exclude offline reconciliation from filtered data")
            }
        }
        let unmasked = TrafficExporter.generateFullJSON(db: db, locationFilter: .single(phoneID))
        expect(unmasked.map { String(decoding: $0, as: UTF8.self).contains(ssid) } == true,
               "opt-out preserves the original SSID")

        // Keep the reader on the original WAL snapshot while a batch commits on the writer.
        let key = Database.HourLocKey(hourTs: hour, locationId: phoneID)
        func phoneTotal() -> UInt64 {
            db.queryTotalsRaw(from: hour, to: hour + 3600, locationFilter: .hotspotOnly).totalUp
        }
        let beforeCommit = db.withReadSnapshot {
            let first = phoneTotal()
            let wrote = db.flushBatch(minutes: [:], hours: [key: TrafficBucket(totalUp: 5)], procHours: [:],
                                      bootTime: 1000, ifLast: [:])
            return wrote && first == 100 && phoneTotal() == first
        }
        expect(beforeCommit == true && phoneTotal() == 105, "consistent reads across concurrent writes")
    }
}
