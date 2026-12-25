import Darwin
import Foundation
import SQLite3

private let SQLITE_TRANSIENT_DESTRUCTOR = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// 基于系统 libsqlite3 的 WAL 持久化存储（v3：无损升级 v2 表并支持多网络位置、空闲上传、上传突发事件、去向分析与 7×24 热力图）
final class Database: @unchecked Sendable {
    static let supportDir: URL = FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("NetMeter", isDirectory: true)

    static var dbURL: URL { supportDir.appendingPathComponent("netmeter.sqlite") }
    static var legacyStatsURL: URL { supportDir.appendingPathComponent("stats.json") }

    private var db: OpaquePointer?
    private var readDB: OpaquePointer?
    private let queue = DispatchQueue(label: "com.local.netmeter.sqlite.write", qos: .utility)
    private let readQueue = DispatchQueue(label: "com.local.netmeter.sqlite.read", qos: .userInitiated)
    private static let onWriteQueueKey = DispatchSpecificKey<Bool>()
    private static let onReadQueueKey = DispatchSpecificKey<Bool>()
    private let baselineCacheLock = NSLock()

    /// 严格队列隔离读取执行器：写队列内直接使用主连接，读队列内使用独立只读连接（若未就绪则串行派发至写队列），外部线程统一经读队列串行路由，杜绝跨线程并发共享 sqlite3* 句柄
    private func withReadConnection<T>(_ fallback: @autoclosure () -> T, _ body: (OpaquePointer) -> T) -> T {
        if DispatchQueue.getSpecific(key: Self.onWriteQueueKey) == true {
            guard let wdb = db else { return fallback() }
            return body(wdb)
        }
        if DispatchQueue.getSpecific(key: Self.onReadQueueKey) == true {
            if let rdb = readDB {
                return body(rdb)
            }
            return queue.sync {
                guard let wdb = self.db else { return fallback() }
                return body(wdb)
            }
        }
        return readQueue.sync {
            if let rdb = self.readDB {
                return body(rdb)
            }
            return self.queue.sync {
                guard let wdb = self.db else { return fallback() }
                return body(wdb)
            }
        }
    }

    private static func enforceSecurePermissions(targetURL: URL, isCustomDB: Bool) {
        if !isCustomDB || targetURL.path.hasPrefix(supportDir.path) {
            _ = Darwin.chmod(supportDir.path, mode_t(0o700))
        }
        for suffix in ["", "-wal", "-shm"] {
            let filePath = targetURL.path + suffix
            if FileManager.default.fileExists(atPath: filePath) {
                _ = Darwin.chmod(filePath, mode_t(0o600))
            }
        }
    }

    // 预编译高频批量写入语句缓存（仅在 self.queue 串行队列内访问）
    private var stmtUpsertMinute: OpaquePointer?
    private var stmtUpsertTotalsHour: OpaquePointer?
    private var stmtUpsertUsageHour: OpaquePointer?
    private var stmtUpsertProxyAttr: OpaquePointer?
    private var stmtUpsertDestHour: OpaquePointer?

    private struct HistoricalBaselineCacheKey: Equatable {
        let dayKey: String
        let todayStart: Int
        let currentHourTs: Int
        let billingStartDay: Int
        let locationFilter: LocationFilterSelection
        let categoryOverrides: [String: AppCategory]
        let clearedStamp: String
    }

    private struct HistoricalBaselineCacheValue {
        let key: HistoricalBaselineCacheKey
        let yesterdaySamePeriod: TrafficBucket
        let preTodayMonthBase: TrafficBucket
        let preTodayCycleBase: TrafficBucket
        let preToday7DaysBase: TrafficBucket
        let preToday30DaysBase: TrafficBucket
        let preTodayMonthHourlyMap: [Int: TrafficBucket]
        let prior7DaysAvgWanUp: UInt64
        let prior7DaysAvgWanDown: UInt64
        let prior7DaysActiveDays: Int
        let prior7DaysUploadAppNames: Set<String>
        let prior7DaysTrafficApps: TrafficAppHistory?
    }

    private var baselineCache: HistoricalBaselineCacheValue? = nil
    private var baselineRevision: UInt64 = 0

    private func invalidateHistoricalBaseline() {
        baselineCacheLock.lock()
        baselineRevision &+= 1
        baselineCache = nil
        baselineCacheLock.unlock()
    }

    init(customURL: URL? = nil) {
        queue.setSpecific(key: Self.onWriteQueueKey, value: true)
        readQueue.setSpecific(key: Self.onReadQueueKey, value: true)
        let isCustom = (customURL != nil)
        let targetURL = customURL ?? Self.dbURL
        try? FileManager.default.createDirectory(
            at: targetURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        Self.enforceSecurePermissions(targetURL: targetURL, isCustomDB: isCustom)
        queue.sync {
            let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
            var openedOK = sqlite3_open_v2(targetURL.path, &db, flags, nil) == SQLITE_OK
            if openedOK {
                // 先设置 busy_timeout，避免多进程/并发启动瞬间锁冲突被 quick_check 误判为损坏
                execRaw("PRAGMA busy_timeout=5000;")
            }
            if openedOK && !verifyDatabaseIntegrityRaw() {
                // 数据库文件确实损坏：保留完整取证副本（含 -wal/-shm）后再重建新库，杜绝静默丢数
                if let broken = db {
                    sqlite3_close_v2(broken)
                    db = nil
                }
                let ts = Int(Date().timeIntervalSince1970)
                let corruptURL = targetURL.deletingPathExtension().appendingPathExtension("corrupt.\(ts).sqlite")
                var movedMain = false
                do {
                    try FileManager.default.moveItem(at: targetURL, to: corruptURL)
                    _ = Darwin.chmod(corruptURL.path, mode_t(0o600))
                    movedMain = true
                } catch {
                    movedMain = false
                }
                if movedMain {
                    for suffix in ["-wal", "-shm"] {
                        let src = URL(fileURLWithPath: targetURL.path + suffix)
                        let dst = URL(fileURLWithPath: corruptURL.path + suffix)
                        if FileManager.default.fileExists(atPath: src.path) {
                            try? FileManager.default.moveItem(at: src, to: dst)
                        }
                    }
                }
                openedOK = sqlite3_open_v2(targetURL.path, &db, flags, nil) == SQLITE_OK
            }
            if openedOK {
                execRaw("PRAGMA journal_mode=WAL;")
                execRaw("PRAGMA synchronous=NORMAL;")
                execRaw("PRAGMA busy_timeout=5000;")
                execRaw("PRAGMA temp_store=MEMORY;")
                execRaw("PRAGMA cache_size=-16384;")
                execRaw("PRAGMA mmap_size=67108864;")
                execRaw("PRAGMA wal_autocheckpoint=1000;")
                Self.enforceSecurePermissions(targetURL: targetURL, isCustomDB: isCustom)
                createOrMigrateV3Schema(isCustomDB: isCustom)
                if !isCustom {
                    migrateLegacyStatsJSONIfNeeded()
                }
                applyV4PerformanceOptimizationIfNeeded()
                Self.enforceSecurePermissions(targetURL: targetURL, isCustomDB: isCustom)
            }
        }
        readQueue.sync {
            let roFlags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX
            if sqlite3_open_v2(targetURL.path, &readDB, roFlags, nil) == SQLITE_OK, let rdb = readDB {
                sqlite3_exec(rdb, "PRAGMA busy_timeout=3000;", nil, nil, nil)
                sqlite3_exec(rdb, "PRAGMA query_only=ON;", nil, nil, nil)
                sqlite3_exec(rdb, "PRAGMA temp_store=MEMORY;", nil, nil, nil)
                sqlite3_exec(rdb, "PRAGMA cache_size=-16384;", nil, nil, nil)
                sqlite3_exec(rdb, "PRAGMA mmap_size=67108864;", nil, nil, nil)
            }
        }
        if !isCustom {
            queue.asyncAfter(deadline: .now() + 2.5) { [weak self] in
                guard let self else { return }
                self.pruneExpiredData(now: Date())
                self.execRaw("PRAGMA wal_checkpoint(PASSIVE);")
                self.execRaw("PRAGMA optimize;")
            }
        }
    }

    private func verifyDatabaseIntegrityRaw() -> Bool {
        guard let db else { return false }
        var stmt: OpaquePointer?
        let rc = sqlite3_prepare_v2(db, "PRAGMA quick_check(1);", -1, &stmt, nil)
        if rc == SQLITE_CORRUPT || rc == SQLITE_NOTADB {
            return false
        }
        guard rc == SQLITE_OK else { return true }
        defer { sqlite3_finalize(stmt) }
        let stepRC = sqlite3_step(stmt)
        if stepRC == SQLITE_CORRUPT || stepRC == SQLITE_NOTADB {
            return false
        }
        if stepRC == SQLITE_ROW {
            let txt = colText(stmt, 0).lowercased()
            return txt == "ok"
        }
        // SQLITE_BUSY / SQLITE_LOCKED 等瞬时锁冲突不应误判为数据库损坏
        return true
    }

    deinit {
        if DispatchQueue.getSpecific(key: Self.onWriteQueueKey) == true {
            finalizeCachedStatementsRaw()
            if let wdb = db {
                sqlite3_close_v2(wdb)
                db = nil
            }
            if let rdb = readDB {
                readDB = nil
                readQueue.async { sqlite3_close_v2(rdb) }
            }
        } else {
            if DispatchQueue.getSpecific(key: Self.onReadQueueKey) == true {
                if let rdb = readDB {
                    sqlite3_close_v2(rdb)
                    readDB = nil
                }
            } else {
                readQueue.sync {
                    if let rdb = readDB {
                        sqlite3_close_v2(rdb)
                        readDB = nil
                    }
                }
            }
            queue.sync {
                finalizeCachedStatementsRaw()
                if let wdb = db {
                    sqlite3_close_v2(wdb)
                    db = nil
                }
            }
        }
    }

    private func finalizeCachedStatementsRaw() {
        if let s = stmtUpsertMinute { sqlite3_finalize(s); stmtUpsertMinute = nil }
        if let s = stmtUpsertTotalsHour { sqlite3_finalize(s); stmtUpsertTotalsHour = nil }
        if let s = stmtUpsertUsageHour { sqlite3_finalize(s); stmtUpsertUsageHour = nil }
        if let s = stmtUpsertProxyAttr { sqlite3_finalize(s); stmtUpsertProxyAttr = nil }
        if let s = stmtUpsertDestHour { sqlite3_finalize(s); stmtUpsertDestHour = nil }
    }

    private func applyV4PerformanceOptimizationIfNeeded() {
        var alteredIdleDown = false
        if tableExistsRaw("samples_minute") && !hasColumnRaw(table: "samples_minute", column: "idle_wan_down") {
            execRaw("ALTER TABLE samples_minute ADD COLUMN idle_wan_down INTEGER NOT NULL DEFAULT 0;")
            alteredIdleDown = true
        }
        if tableExistsRaw("totals_hour") && !hasColumnRaw(table: "totals_hour", column: "idle_wan_down") {
            execRaw("ALTER TABLE totals_hour ADD COLUMN idle_wan_down INTEGER NOT NULL DEFAULT 0;")
            alteredIdleDown = true
        }
        if alteredIdleDown {
            finalizeCachedStatementsRaw()
        }
        execRaw("""
        DROP INDEX IF EXISTS idx_dest_hour_ts;
        DROP INDEX IF EXISTS idx_totals_hour_ts;
        DROP INDEX IF EXISTS idx_usage_hour_ts;
        DROP INDEX IF EXISTS idx_proxy_attr_ts;
        CREATE INDEX IF NOT EXISTS idx_usage_hour_proc_ts ON usage_hour(process, hour_ts);
        """)
        guard getMetaRaw("schema_v4_perf_optimized") != "1" else { return }
        mergeDuplicateBlankLocationsRaw()
        cleanupNonPublicDestinationsRaw()
        pruneFragmentedProxyDestinationsRaw()
        pruneExpiredData(now: Date())
        setMetaRaw("schema_v4_perf_optimized", "1")
    }

    // MARK: - v3 Schema & Lossless v2 Migration

    private func createOrMigrateV3Schema(isCustomDB: Bool) {
        execRaw("""
        CREATE TABLE IF NOT EXISTS meta (
            key TEXT PRIMARY KEY,
            value TEXT NOT NULL
        );
        CREATE TABLE IF NOT EXISTS locations (
            location_id TEXT PRIMARY KEY,
            name TEXT NOT NULL,
            ssid TEXT NOT NULL DEFAULT '',
            gateway_mac TEXT NOT NULL DEFAULT '',
            interface_name TEXT NOT NULL DEFAULT '',
            include_in_isp INTEGER NOT NULL DEFAULT 1,
            created_ts INTEGER NOT NULL,
            last_seen_ts INTEGER NOT NULL
        );
        CREATE TABLE IF NOT EXISTS upload_events (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            location_id TEXT NOT NULL DEFAULT 'default',
            start_ts INTEGER NOT NULL,
            end_ts INTEGER NOT NULL,
            total_wan_up INTEGER NOT NULL DEFAULT 0,
            peak_rate_bps REAL NOT NULL DEFAULT 0,
            was_idle INTEGER NOT NULL DEFAULT 0,
            top_apps_json TEXT NOT NULL DEFAULT '[]',
            top_dests_json TEXT NOT NULL DEFAULT '[]',
            series_json TEXT NOT NULL DEFAULT '[]'
        );
        CREATE INDEX IF NOT EXISTS idx_upload_events_start ON upload_events(start_ts);
        CREATE TABLE IF NOT EXISTS destinations_hour (
            hour_ts INTEGER NOT NULL,
            location_id TEXT NOT NULL DEFAULT 'default',
            dest_key TEXT NOT NULL,
            service_name TEXT NOT NULL DEFAULT '',
            is_proxied INTEGER NOT NULL DEFAULT 0,
            app_process TEXT NOT NULL,
            bundle_id TEXT NOT NULL DEFAULT '',
            wan_up INTEGER NOT NULL DEFAULT 0,
            wan_down INTEGER NOT NULL DEFAULT 0,
            first_seen_ts INTEGER NOT NULL,
            last_seen_ts INTEGER NOT NULL,
            PRIMARY KEY (hour_ts, location_id, dest_key, app_process)
        );
        """)

        let hasExistingTotals = tableExistsRaw("totals_hour")
        let hasExistingSamples = tableExistsRaw("samples_minute")
        let hasExistingUsage = tableExistsRaw("usage_hour")
        let hasExistingProxy = tableExistsRaw("proxy_attribution_hour")

        if !hasExistingTotals && !hasExistingSamples && !hasExistingUsage && !hasExistingProxy {
            createCoreV3TablesRaw()
            setMetaRaw("schema_v3_migrated", "1")
            return
        }

        let totalsHasLoc = !hasExistingTotals || hasColumnRaw(table: "totals_hour", column: "location_id")
        let samplesHasLoc = !hasExistingSamples || hasColumnRaw(table: "samples_minute", column: "location_id")
        let usageHasLoc = !hasExistingUsage || hasColumnRaw(table: "usage_hour", column: "location_id")
        let proxyHasLoc = !hasExistingProxy || hasColumnRaw(table: "proxy_attribution_hour", column: "location_id")
        let alreadyV3 = totalsHasLoc && samplesHasLoc && usageHasLoc && proxyHasLoc

        if alreadyV3 {
            // 补齐任何缺失的 v3 核心表并标记完成
            createCoreV3TablesRaw()
            setMetaRaw("schema_v3_migrated", "1")
            return
        }

        // 原子无损升级现有 v2 数据库：检查每一条 DDL/DML 返回值，任何一步失败立即全量 ROLLBACK，绝不提交半迁移残表
        let det = isCustomDB
            ? DetectedNetworkLocation(locationId: "default", suggestedName: "默认网络", ssid: "", gatewayIP: "", gatewayMAC: "", interfaceName: "en0", isHotspotLikely: false)
            : LocationDetector.detectCurrent()
        let seedLocId = det.locationId == "loc_offline" ? "loc_home_default" : det.locationId
        let nowTs = Int(Date().timeIntervalSince1970)
        ensureLocationExistsRaw(
            locationId: seedLocId,
            suggestedName: det.suggestedName == "未连接网络" ? "家庭网络" : det.suggestedName,
            ssid: det.ssid,
            gatewayMAC: det.gatewayMAC,
            interfaceName: det.interfaceName,
            includeInISP: !det.isHotspotLikely,
            nowTs: nowTs
        )

        guard execCheckedRaw("BEGIN IMMEDIATE TRANSACTION;") else { return }
        var ok = true

        // 1. samples_minute
        if !hasExistingSamples {
            ok = ok && execCheckedRaw("""
            CREATE TABLE samples_minute (
                ts INTEGER NOT NULL,
                location_id TEXT NOT NULL DEFAULT 'default',
                wan_up INTEGER NOT NULL DEFAULT 0,
                wan_down INTEGER NOT NULL DEFAULT 0,
                lan_up INTEGER NOT NULL DEFAULT 0,
                lan_down INTEGER NOT NULL DEFAULT 0,
                total_up INTEGER NOT NULL DEFAULT 0,
                total_down INTEGER NOT NULL DEFAULT 0,
                idle_wan_up INTEGER NOT NULL DEFAULT 0,
                PRIMARY KEY (ts, location_id)
            );
            """)
        } else if !samplesHasLoc {
            ok = ok && execCheckedRaw("DROP TABLE IF EXISTS samples_minute_v3;")
            ok = ok && execCheckedRaw("""
            CREATE TABLE samples_minute_v3 (
                ts INTEGER NOT NULL,
                location_id TEXT NOT NULL DEFAULT 'default',
                wan_up INTEGER NOT NULL DEFAULT 0,
                wan_down INTEGER NOT NULL DEFAULT 0,
                lan_up INTEGER NOT NULL DEFAULT 0,
                lan_down INTEGER NOT NULL DEFAULT 0,
                total_up INTEGER NOT NULL DEFAULT 0,
                total_down INTEGER NOT NULL DEFAULT 0,
                idle_wan_up INTEGER NOT NULL DEFAULT 0,
                PRIMARY KEY (ts, location_id)
            );
            """)
            ok = ok && execParameterizedRaw("""
            INSERT INTO samples_minute_v3 (ts, location_id, wan_up, wan_down, lan_up, lan_down, total_up, total_down, idle_wan_up)
            SELECT ts, ?1, wan_up, wan_down, lan_up, lan_down, total_up, total_down, 0 FROM samples_minute;
            """, params: [seedLocId])
            ok = ok && execCheckedRaw("DROP TABLE samples_minute;")
            ok = ok && execCheckedRaw("ALTER TABLE samples_minute_v3 RENAME TO samples_minute;")
        }

        // 2. totals_hour
        if !hasExistingTotals {
            ok = ok && execCheckedRaw("""
            CREATE TABLE totals_hour (
                hour_ts INTEGER NOT NULL,
                location_id TEXT NOT NULL DEFAULT 'default',
                total_up INTEGER NOT NULL DEFAULT 0,
                total_down INTEGER NOT NULL DEFAULT 0,
                lan_up INTEGER NOT NULL DEFAULT 0,
                lan_down INTEGER NOT NULL DEFAULT 0,
                wan_up INTEGER NOT NULL DEFAULT 0,
                wan_down INTEGER NOT NULL DEFAULT 0,
                idle_wan_up INTEGER NOT NULL DEFAULT 0,
                PRIMARY KEY (hour_ts, location_id)
            );
            """)
        } else if !totalsHasLoc {
            ok = ok && execCheckedRaw("DROP TABLE IF EXISTS totals_hour_v3;")
            ok = ok && execCheckedRaw("""
            CREATE TABLE totals_hour_v3 (
                hour_ts INTEGER NOT NULL,
                location_id TEXT NOT NULL DEFAULT 'default',
                total_up INTEGER NOT NULL DEFAULT 0,
                total_down INTEGER NOT NULL DEFAULT 0,
                lan_up INTEGER NOT NULL DEFAULT 0,
                lan_down INTEGER NOT NULL DEFAULT 0,
                wan_up INTEGER NOT NULL DEFAULT 0,
                wan_down INTEGER NOT NULL DEFAULT 0,
                idle_wan_up INTEGER NOT NULL DEFAULT 0,
                PRIMARY KEY (hour_ts, location_id)
            );
            """)
            ok = ok && execParameterizedRaw("""
            INSERT INTO totals_hour_v3 (hour_ts, location_id, total_up, total_down, lan_up, lan_down, wan_up, wan_down, idle_wan_up)
            SELECT hour_ts, ?1, total_up, total_down, lan_up, lan_down, wan_up, wan_down, 0 FROM totals_hour;
            """, params: [seedLocId])
            ok = ok && execCheckedRaw("DROP TABLE totals_hour;")
            ok = ok && execCheckedRaw("ALTER TABLE totals_hour_v3 RENAME TO totals_hour;")
        }

        // 3. usage_hour
        if !hasExistingUsage {
            ok = ok && execCheckedRaw("""
            CREATE TABLE usage_hour (
                hour_ts INTEGER NOT NULL,
                location_id TEXT NOT NULL DEFAULT 'default',
                process TEXT NOT NULL,
                bundle_id TEXT NOT NULL DEFAULT '',
                path TEXT NOT NULL DEFAULT '',
                wan_up INTEGER NOT NULL DEFAULT 0,
                wan_down INTEGER NOT NULL DEFAULT 0,
                lan_up INTEGER NOT NULL DEFAULT 0,
                lan_down INTEGER NOT NULL DEFAULT 0,
                idle_wan_up INTEGER NOT NULL DEFAULT 0,
                PRIMARY KEY (hour_ts, location_id, process)
            );
            CREATE INDEX IF NOT EXISTS idx_usage_hour_proc_ts ON usage_hour(process, hour_ts);
            """)
        } else if !usageHasLoc {
            ok = ok && execCheckedRaw("DROP TABLE IF EXISTS usage_hour_v3;")
            ok = ok && execCheckedRaw("""
            CREATE TABLE usage_hour_v3 (
                hour_ts INTEGER NOT NULL,
                location_id TEXT NOT NULL DEFAULT 'default',
                process TEXT NOT NULL,
                bundle_id TEXT NOT NULL DEFAULT '',
                path TEXT NOT NULL DEFAULT '',
                wan_up INTEGER NOT NULL DEFAULT 0,
                wan_down INTEGER NOT NULL DEFAULT 0,
                lan_up INTEGER NOT NULL DEFAULT 0,
                lan_down INTEGER NOT NULL DEFAULT 0,
                idle_wan_up INTEGER NOT NULL DEFAULT 0,
                PRIMARY KEY (hour_ts, location_id, process)
            );
            """)
            ok = ok && execParameterizedRaw("""
            INSERT INTO usage_hour_v3 (hour_ts, location_id, process, bundle_id, path, wan_up, wan_down, lan_up, lan_down, idle_wan_up)
            SELECT hour_ts, ?1, process, bundle_id, path, wan_up, wan_down, lan_up, lan_down, 0 FROM usage_hour;
            """, params: [seedLocId])
            ok = ok && execCheckedRaw("DROP TABLE usage_hour;")
            ok = ok && execCheckedRaw("ALTER TABLE usage_hour_v3 RENAME TO usage_hour;")
            ok = ok && execCheckedRaw("CREATE INDEX IF NOT EXISTS idx_usage_hour_proc_ts ON usage_hour(process, hour_ts);")
        }

        // 4. proxy_attribution_hour
        if !hasExistingProxy {
            ok = ok && execCheckedRaw("""
            CREATE TABLE proxy_attribution_hour (
                hour_ts INTEGER NOT NULL,
                location_id TEXT NOT NULL DEFAULT 'default',
                proxy_process TEXT NOT NULL,
                app_process TEXT NOT NULL,
                bundle_id TEXT NOT NULL DEFAULT '',
                path TEXT NOT NULL DEFAULT '',
                est_wan_up INTEGER NOT NULL DEFAULT 0,
                est_wan_down INTEGER NOT NULL DEFAULT 0,
                est_idle_wan_up INTEGER NOT NULL DEFAULT 0,
                PRIMARY KEY (hour_ts, location_id, proxy_process, app_process)
            );
            """)
        } else if !proxyHasLoc {
            ok = ok && execCheckedRaw("DROP TABLE IF EXISTS proxy_attribution_hour_v3;")
            ok = ok && execCheckedRaw("""
            CREATE TABLE proxy_attribution_hour_v3 (
                hour_ts INTEGER NOT NULL,
                location_id TEXT NOT NULL DEFAULT 'default',
                proxy_process TEXT NOT NULL,
                app_process TEXT NOT NULL,
                bundle_id TEXT NOT NULL DEFAULT '',
                path TEXT NOT NULL DEFAULT '',
                est_wan_up INTEGER NOT NULL DEFAULT 0,
                est_wan_down INTEGER NOT NULL DEFAULT 0,
                est_idle_wan_up INTEGER NOT NULL DEFAULT 0,
                PRIMARY KEY (hour_ts, location_id, proxy_process, app_process)
            );
            """)
            ok = ok && execParameterizedRaw("""
            INSERT INTO proxy_attribution_hour_v3 (hour_ts, location_id, proxy_process, app_process, bundle_id, path, est_wan_up, est_wan_down, est_idle_wan_up)
            SELECT hour_ts, ?1, proxy_process, app_process, bundle_id, path, est_wan_up, est_wan_down, 0 FROM proxy_attribution_hour;
            """, params: [seedLocId])
            ok = ok && execCheckedRaw("DROP TABLE proxy_attribution_hour;")
            ok = ok && execCheckedRaw("ALTER TABLE proxy_attribution_hour_v3 RENAME TO proxy_attribution_hour;")
        }

        ok = ok && setMetaCheckedRaw("schema_v3_migrated", "1")
        if ok && execCheckedRaw("COMMIT;") {
            return
        } else {
            execRaw("ROLLBACK;")
        }
    }

    private func createCoreV3TablesRaw() {
        execRaw("""
        CREATE TABLE IF NOT EXISTS samples_minute (
            ts INTEGER NOT NULL,
            location_id TEXT NOT NULL DEFAULT 'default',
            wan_up INTEGER NOT NULL DEFAULT 0,
            wan_down INTEGER NOT NULL DEFAULT 0,
            lan_up INTEGER NOT NULL DEFAULT 0,
            lan_down INTEGER NOT NULL DEFAULT 0,
            total_up INTEGER NOT NULL DEFAULT 0,
            total_down INTEGER NOT NULL DEFAULT 0,
            idle_wan_up INTEGER NOT NULL DEFAULT 0,
            idle_wan_down INTEGER NOT NULL DEFAULT 0,
            PRIMARY KEY (ts, location_id)
        );
        CREATE TABLE IF NOT EXISTS totals_hour (
            hour_ts INTEGER NOT NULL,
            location_id TEXT NOT NULL DEFAULT 'default',
            total_up INTEGER NOT NULL DEFAULT 0,
            total_down INTEGER NOT NULL DEFAULT 0,
            lan_up INTEGER NOT NULL DEFAULT 0,
            lan_down INTEGER NOT NULL DEFAULT 0,
            wan_up INTEGER NOT NULL DEFAULT 0,
            wan_down INTEGER NOT NULL DEFAULT 0,
            idle_wan_up INTEGER NOT NULL DEFAULT 0,
            idle_wan_down INTEGER NOT NULL DEFAULT 0,
            PRIMARY KEY (hour_ts, location_id)
        );
        CREATE TABLE IF NOT EXISTS usage_hour (
            hour_ts INTEGER NOT NULL,
            location_id TEXT NOT NULL DEFAULT 'default',
            process TEXT NOT NULL,
            bundle_id TEXT NOT NULL DEFAULT '',
            path TEXT NOT NULL DEFAULT '',
            wan_up INTEGER NOT NULL DEFAULT 0,
            wan_down INTEGER NOT NULL DEFAULT 0,
            lan_up INTEGER NOT NULL DEFAULT 0,
            lan_down INTEGER NOT NULL DEFAULT 0,
            idle_wan_up INTEGER NOT NULL DEFAULT 0,
            PRIMARY KEY (hour_ts, location_id, process)
        );
        CREATE INDEX IF NOT EXISTS idx_usage_hour_proc_ts ON usage_hour(process, hour_ts);
        CREATE TABLE IF NOT EXISTS proxy_attribution_hour (
            hour_ts INTEGER NOT NULL,
            location_id TEXT NOT NULL DEFAULT 'default',
            proxy_process TEXT NOT NULL,
            app_process TEXT NOT NULL,
            bundle_id TEXT NOT NULL DEFAULT '',
            path TEXT NOT NULL DEFAULT '',
            est_wan_up INTEGER NOT NULL DEFAULT 0,
            est_wan_down INTEGER NOT NULL DEFAULT 0,
            est_idle_wan_up INTEGER NOT NULL DEFAULT 0,
            PRIMARY KEY (hour_ts, location_id, proxy_process, app_process)
        );
        """)
    }

    private func tableExistsRaw(_ name: String) -> Bool {
        guard let db else { return false }
        var stmt: OpaquePointer?
        let sql = "SELECT 1 FROM sqlite_master WHERE type='table' AND name=?1;"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, name)
        return sqlite3_step(stmt) == SQLITE_ROW
    }

    private func hasColumnRaw(table: String, column: String) -> Bool {
        guard let db else { return false }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA table_info(\(table));", -1, &stmt, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW {
            if colText(stmt, 1) == column { return true }
        }
        return false
    }

    // MARK: - Legacy stats.json Migration

    private struct LegacyDayStat: Decodable {
        var up: UInt64 = 0
        var down: UInt64 = 0
        var lanUp: UInt64 = 0
        var lanDown: UInt64 = 0
        var procUp: [String: UInt64] = [:]
        var procDown: [String: UInt64] = [:]
        var procLanUp: [String: UInt64] = [:]
        var procLanDown: [String: UInt64] = [:]
    }

    private struct LegacyStoreData: Decodable {
        var days: [String: LegacyDayStat] = [:]
        var bootTime: Int = 0
        var ifLast: [String: [UInt64]] = [:]
        var since: Date?
    }

    private func migrateLegacyStatsJSONIfNeeded() {
        if getMetaRaw("migrated_v1_stats_json") == "1" { return }
        let url = Self.legacyStatsURL
        guard FileManager.default.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url) else {
            setMetaRaw("migrated_v1_stats_json", "1")
            return
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let legacy = try? decoder.decode(LegacyStoreData.self, from: data) else { return }

        let det = LocationDetector.detectCurrent()
        let locId = det.locationId == "loc_offline" ? "loc_home_default" : det.locationId
        ensureLocationExistsRaw(
            locationId: locId,
            suggestedName: det.suggestedName == "未连接网络" ? "家庭网络" : det.suggestedName,
            ssid: det.ssid,
            gatewayMAC: det.gatewayMAC,
            interfaceName: det.interfaceName,
            includeInISP: true,
            nowTs: Int(Date().timeIntervalSince1970)
        )

        let fileMtime = (try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date) ?? Date()
        let todayKey = Fmt.dayKeyFormatter.string(from: Date())

        execRaw("BEGIN IMMEDIATE TRANSACTION;")
        for (dayStr, d) in legacy.days {
            guard let dayDate = Fmt.dayKeyFormatter.date(from: dayStr) else { continue }
            let hourTs: Int
            if dayStr == todayKey {
                let candidate = TimeBucket.startOfHour(fileMtime)
                let dayStart = TimeBucket.startOfDay(dayDate)
                let dayEnd = TimeBucket.endOfDay(dayDate) - 3600
                hourTs = min(max(candidate, dayStart), dayEnd)
            } else {
                hourTs = TimeBucket.startOfDay(dayDate)
            }

            let sumProcWanUp = d.procUp.values.reduce(0, &+)
            let sumProcWanDown = d.procDown.values.reduce(0, &+)

            upsertTotalsHourRaw(
                hourTs: hourTs,
                locationId: locId,
                bucket: TrafficBucket(
                    wanUp: sumProcWanUp,
                    wanDown: sumProcWanDown,
                    lanUp: d.lanUp,
                    lanDown: d.lanDown,
                    totalUp: d.up,
                    totalDown: d.down,
                    idleWanUp: 0
                )
            )

            var allProcs = Set<String>()
            allProcs.formUnion(d.procUp.keys)
            allProcs.formUnion(d.procDown.keys)
            allProcs.formUnion(d.procLanUp.keys)
            allProcs.formUnion(d.procLanDown.keys)

            for proc in allProcs {
                upsertUsageHourRaw(
                    hourTs: hourTs,
                    locationId: locId,
                    rec: ProcessDeltaRecord(
                        process: proc,
                        bundleId: "",
                        path: "",
                        wanUp: d.procUp[proc] ?? 0,
                        wanDown: d.procDown[proc] ?? 0,
                        lanUp: d.procLanUp[proc] ?? 0,
                        lanDown: d.procLanDown[proc] ?? 0,
                        idleWanUp: 0
                    )
                )
            }
        }

        if legacy.bootTime > 0 && getMetaRaw("boot_time") == nil {
            setMetaRaw("boot_time", String(legacy.bootTime))
        }
        if !legacy.ifLast.isEmpty && getMetaRaw("if_last") == nil,
           let ifData = try? JSONEncoder().encode(legacy.ifLast),
           let ifStr = String(data: ifData, encoding: .utf8) {
            setMetaRaw("if_last", ifStr)
        }
        if let since = legacy.since {
            setMetaRaw("since_ts", String(Int(since.timeIntervalSince1970)))
        }
        setMetaRaw("migrated_v1_stats_json", "1")
        execRaw("COMMIT;")
    }

    // MARK: - Locations Management

    func registerOrTouchLocation(_ det: DetectedNetworkLocation) -> NetworkLocationRecord {
        queue.sync {
            let nowTs = Int(Date().timeIntervalSince1970)
            let existing = queryAllLocationsRaw()

            // 内部停机差额补算桶始终独立落盘，绝不与真实网卡位置合并，且真实位置匹配时排除内部桶
            if det.locationId == "loc_unattributed_gap" {
                ensureLocationExistsRaw(
                    locationId: "loc_unattributed_gap",
                    suggestedName: det.suggestedName,
                    ssid: "",
                    gatewayMAC: "",
                    interfaceName: det.interfaceName,
                    includeInISP: false,
                    nowTs: nowTs
                )
                return queryAllLocationsRaw().first(where: { $0.locationId == "loc_unattributed_gap" }) ?? NetworkLocationRecord(
                    locationId: "loc_unattributed_gap",
                    name: det.suggestedName,
                    ssid: "",
                    gatewayMAC: "",
                    interfaceName: det.interfaceName,
                    includeInISP: false,
                    createdTs: nowTs,
                    lastSeenTs: nowTs
                )
            }

            let realExisting = existing.filter { !$0.isInternalGapBucket }
            var resolvedLocId = det.locationId == "loc_offline" ? "loc_home_default" : det.locationId
            if !det.gatewayMAC.isEmpty {
                if let exactSameMACAndSSID = realExisting.first(where: { $0.gatewayMAC == det.gatewayMAC && $0.ssid == det.ssid }) {
                    resolvedLocId = exactSameMACAndSSID.locationId
                } else if let upgradedSSIDRow = realExisting.first(where: {
                    $0.gatewayMAC == det.gatewayMAC && ($0.ssid.isEmpty || det.ssid.isEmpty)
                }) {
                    // 兼容旧版空白 SSID 记录：授予定位权限拿到真实 SSID（或暂时脱敏）时复用同一网关 MAC 的原 location_id，绝不拆分账单
                    resolvedLocId = upgradedSSIDRow.locationId
                } else if let blankMACRow = realExisting.first(where: {
                    $0.gatewayMAC.isEmpty
                        && $0.interfaceName == det.interfaceName
                        && ($0.ssid == det.ssid || $0.ssid.isEmpty)
                }) {
                    resolvedLocId = blankMACRow.locationId
                }
            }

            ensureLocationExistsRaw(
                locationId: resolvedLocId,
                suggestedName: det.suggestedName == "未连接网络" ? "家庭网络" : det.suggestedName,
                ssid: det.ssid,
                gatewayMAC: det.gatewayMAC,
                interfaceName: det.interfaceName,
                includeInISP: !det.isHotspotLikely,
                nowTs: nowTs
            )
            return queryAllLocationsRaw().first(where: { $0.locationId == resolvedLocId }) ?? NetworkLocationRecord(
                locationId: resolvedLocId,
                name: det.suggestedName,
                ssid: det.ssid,
                gatewayMAC: det.gatewayMAC,
                interfaceName: det.interfaceName,
                includeInISP: !det.isHotspotLikely,
                createdTs: nowTs,
                lastSeenTs: nowTs
            )
        }
    }

    func updateLocation(locationId: String, name: String, includeInISP: Bool, completion: (@MainActor @Sendable () -> Void)? = nil) {
        queue.async { [weak self] in
            guard let self, let db = self.db else { return }
            let sql = "UPDATE locations SET name = ?1, include_in_isp = ?2 WHERE location_id = ?3;"
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                self.bindText(stmt, 1, name)
                sqlite3_bind_int(stmt, 2, includeInISP ? 1 : 0)
                self.bindText(stmt, 3, locationId)
                sqlite3_step(stmt)
                sqlite3_finalize(stmt)
            }
            self.invalidateHistoricalBaseline()
            if let completion { DispatchQueue.main.async { completion() } }
        }
    }

    func fetchLocationsAsync(completion: @escaping @MainActor @Sendable ([NetworkLocationRecord]) -> Void) {
        readQueue.async { [weak self] in
            let list = self?.queryAllLocationsRaw() ?? []
            DispatchQueue.main.async { completion(list) }
        }
    }

    private func ensureLocationExistsRaw(
        locationId: String,
        suggestedName: String,
        ssid: String,
        gatewayMAC: String,
        interfaceName: String,
        includeInISP: Bool,
        nowTs: Int
    ) {
        guard let db else { return }
        // 严格遵循传入的 includeInISP：手机热点或未归属停机续算位置始终默认不计入家庭宽带对账（即便它是首次启动时发现的第 1 个位置）
        let defaultInclude = includeInISP
        let sql = """
        INSERT INTO locations (location_id, name, ssid, gateway_mac, interface_name, include_in_isp, created_ts, last_seen_ts)
        VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)
        ON CONFLICT(location_id) DO UPDATE SET
            last_seen_ts = excluded.last_seen_ts,
            name = CASE
                WHEN locations.ssid = '' AND excluded.ssid != ''
                     AND (locations.name LIKE 'Wi-Fi (%' OR locations.name LIKE 'Wi‑Fi (%' OR locations.name = '无线网络')
                THEN excluded.name
                ELSE locations.name
            END,
            include_in_isp = CASE
                WHEN locations.ssid = '' AND excluded.ssid != ''
                     AND (locations.name LIKE 'Wi-Fi (%' OR locations.name LIKE 'Wi‑Fi (%' OR locations.name = '无线网络')
                THEN excluded.include_in_isp
                ELSE locations.include_in_isp
            END,
            ssid = CASE WHEN excluded.ssid != '' THEN excluded.ssid ELSE locations.ssid END,
            interface_name = CASE WHEN excluded.interface_name != '' AND excluded.interface_name != '—' THEN excluded.interface_name ELSE locations.interface_name END,
            gateway_mac = CASE WHEN excluded.gateway_mac != '' THEN excluded.gateway_mac ELSE locations.gateway_mac END;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, locationId)
        bindText(stmt, 2, suggestedName)
        bindText(stmt, 3, ssid)
        bindText(stmt, 4, gatewayMAC)
        bindText(stmt, 5, interfaceName)
        sqlite3_bind_int(stmt, 6, defaultInclude ? 1 : 0)
        sqlite3_bind_int64(stmt, 7, Int64(nowTs))
        sqlite3_bind_int64(stmt, 8, Int64(nowTs))
        sqlite3_step(stmt)
    }

    func fetchAllLocationsForExport(locationFilter: LocationFilterSelection = .allLocations) -> [NetworkLocationRecord] {
        queryAllLocationsRaw(locationFilter: locationFilter)
    }

    private func queryAllLocationsRaw(locationFilter: LocationFilterSelection = .allLocations) -> [NetworkLocationRecord] {
        withReadConnection([]) { db in
            let filter = locationSQLClause(for: locationFilter, paramIndex: 1)
            let sql = """
            SELECT location_id, name, ssid, gateway_mac, interface_name, include_in_isp, created_ts, last_seen_ts
            FROM locations WHERE \(filter.clause) ORDER BY last_seen_ts DESC;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
            defer { sqlite3_finalize(stmt) }
            if let loc = filter.bindLoc { bindText(stmt, 1, loc) }
            var out: [NetworkLocationRecord] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                out.append(NetworkLocationRecord(
                    locationId: colText(stmt, 0),
                    name: colText(stmt, 1),
                    ssid: colText(stmt, 2),
                    gatewayMAC: colText(stmt, 3),
                    interfaceName: colText(stmt, 4),
                    includeInISP: sqlite3_column_int(stmt, 5) != 0,
                    createdTs: Int(sqlite3_column_int64(stmt, 6)),
                    lastSeenTs: Int(sqlite3_column_int64(stmt, 7))
                ))
            }
            return out
        }
    }

    private func locationSQLClause(
        for filter: LocationFilterSelection,
        paramIndex: Int32 = 3,
        columnName: String = "location_id"
    ) -> (clause: String, bindLoc: String?) {
        switch filter {
        case .allLocations:
            return ("1=1", nil)
        case .ispCountedOnly, .hotspotOnly:
            let included = filter == .ispCountedOnly ? 1 : 0
            return ("\(columnName) IN (SELECT location_id FROM locations WHERE include_in_isp = \(included) AND location_id NOT IN ('loc_unattributed_gap', 'loc_offline'))", nil)
        case .single(let locId):
            // 自动聚合同名网络环境的所有历史拆分 location_id，既消除重复菜单项又不丢失任何一字节历史流量
            let normExpr = "TRIM(REPLACE(REPLACE(REPLACE(REPLACE(name, '（', '('), '）', ')'), ' (', '('), '(', ' ('))"
            return (
                "\(columnName) IN (SELECT location_id FROM locations WHERE location_id = ?\(paramIndex) OR \(normExpr) = (SELECT \(normExpr) FROM locations WHERE location_id = ?\(paramIndex)))",
                locId
            )
        }
    }

    // MARK: - Batch Flush & Events

    struct ProcessDeltaRecord: Sendable {
        var process: String
        var bundleId: String
        var path: String
        var wanUp: UInt64 = 0
        var wanDown: UInt64 = 0
        var lanUp: UInt64 = 0
        var lanDown: UInt64 = 0
        var idleWanUp: UInt64 = 0
    }

    struct ProxyAttributionRecord: Sendable {
        var proxyProcess: String
        var appProcess: String
        var bundleId: String
        var path: String
        var estWanUp: UInt64 = 0
        var estWanDown: UInt64 = 0
        var estIdleWanUp: UInt64 = 0
    }

    struct DestinationDeltaRecord: Sendable {
        var destKey: String
        var serviceName: String
        var isProxied: Bool
        var appProcess: String
        var bundleId: String
        var wanUp: UInt64 = 0
        var wanDown: UInt64 = 0
        var seenTs: Int
        var sampleRemoteIP: String = ""
    }

    struct MinuteLocKey: Hashable, Sendable {
        let ts: Int
        let locationId: String
    }

    struct HourLocKey: Hashable, Sendable {
        let hourTs: Int
        let locationId: String
    }

    @discardableResult
    func flushBatch(
        minutes: [MinuteLocKey: TrafficBucket],
        hours: [HourLocKey: TrafficBucket],
        procHours: [HourLocKey: [String: ProcessDeltaRecord]],
        proxyAttrHours: [HourLocKey: [String: ProxyAttributionRecord]] = [:],
        destHours: [HourLocKey: [String: DestinationDeltaRecord]] = [:],
        bootTime: Int,
        ifLast: [String: [UInt64]],
        lastLocationId: String? = nil
    ) -> Bool {
        queue.sync {
            guard execCheckedRaw("BEGIN IMMEDIATE TRANSACTION;") else { return false }
            var ok = true

            for (k, b) in minutes where ok {
                ok = upsertSampleMinuteRaw(ts: k.ts, locationId: k.locationId, bucket: b)
            }
            for (k, b) in hours where ok {
                ok = upsertTotalsHourRaw(hourTs: k.hourTs, locationId: k.locationId, bucket: b)
            }
            for (k, procMap) in procHours where ok {
                for (_, rec) in procMap where ok {
                    ok = upsertUsageHourRaw(hourTs: k.hourTs, locationId: k.locationId, rec: rec)
                }
            }
            for (k, attrMap) in proxyAttrHours where ok {
                for (_, rec) in attrMap where ok {
                    ok = upsertProxyAttributionHourRaw(hourTs: k.hourTs, locationId: k.locationId, rec: rec)
                }
            }
            for (k, dMap) in destHours where ok {
                for (_, rec) in dMap where ok {
                    ok = upsertDestinationHourRaw(hourTs: k.hourTs, locationId: k.locationId, rec: rec)
                }
            }

            if ok {
                ok = setMetaCheckedRaw("boot_time", String(bootTime))
            }
            if ok, let d = try? JSONEncoder().encode(ifLast),
               let s = String(data: d, encoding: .utf8) {
                ok = setMetaCheckedRaw("if_last", s)
            }
            if ok, let locId = lastLocationId, !locId.isEmpty {
                ok = setMetaCheckedRaw("last_location_id", locId)
            }
            if ok && getMetaRaw("since_ts") == nil {
                ok = setMetaCheckedRaw("since_ts", String(Int(Date().timeIntervalSince1970)))
            }

            if ok && execCheckedRaw("COMMIT;") {
                // 跨零点的采集窗口可能在新日第一次聚合之后才补写昨日记录。
                let today = TimeBucket.startOfDay()
                if hours.keys.contains(where: { $0.hourTs < today })
                    || procHours.keys.contains(where: { $0.hourTs < today })
                    || proxyAttrHours.keys.contains(where: { $0.hourTs < today }) {
                    invalidateHistoricalBaseline()
                }
                return true
            } else {
                execRaw("ROLLBACK;")
                return false
            }
        }
    }

    /// 供测试代码简便插入默认位置批次
    func flushSimpleBatchForTest(
        locationId: String = "default",
        hours: [Int: TrafficBucket],
        procHours: [Int: [String: ProcessDeltaRecord]] = [:],
        proxyAttrHours: [Int: [String: ProxyAttributionRecord]] = [:],
        destHours: [Int: [String: DestinationDeltaRecord]] = [:]
    ) {
        var hMap: [HourLocKey: TrafficBucket] = [:]
        for (h, b) in hours { hMap[HourLocKey(hourTs: h, locationId: locationId)] = b }
        var pMap: [HourLocKey: [String: ProcessDeltaRecord]] = [:]
        for (h, m) in procHours { pMap[HourLocKey(hourTs: h, locationId: locationId)] = m }
        var aMap: [HourLocKey: [String: ProxyAttributionRecord]] = [:]
        for (h, m) in proxyAttrHours { aMap[HourLocKey(hourTs: h, locationId: locationId)] = m }
        var dMap: [HourLocKey: [String: DestinationDeltaRecord]] = [:]
        for (h, m) in destHours { dMap[HourLocKey(hourTs: h, locationId: locationId)] = m }
        queue.sync {
            ensureLocationExistsRaw(locationId: locationId, suggestedName: "家里（以太网）", ssid: "", gatewayMAC: "", interfaceName: "en0", includeInISP: true, nowTs: Int(Date().timeIntervalSince1970))
        }
        _ = flushBatch(minutes: [:], hours: hMap, procHours: pMap, proxyAttrHours: aMap, destHours: dMap, bootTime: Counters.bootTime(), ifLast: [:])
    }

    func upsertUploadEvent(_ event: UploadEventRecord) -> Int64 {
        queue.sync {
            guard let db else { return -1 }
            let enc = JSONEncoder()
            let appsJSON = (try? String(data: enc.encode(event.topApps), encoding: .utf8)) ?? "[]"
            let destsJSON = (try? String(data: enc.encode(event.topDestinations), encoding: .utf8)) ?? "[]"
            let seriesJSON = (try? String(data: enc.encode(event.rateSeries), encoding: .utf8)) ?? "[]"

            if event.id > 0 {
                let sql = """
                UPDATE upload_events
                SET end_ts = ?1, total_wan_up = ?2, peak_rate_bps = ?3, was_idle = ?4,
                    top_apps_json = ?5, top_dests_json = ?6, series_json = ?7
                WHERE id = ?8;
                """
                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return -1 }
                defer { sqlite3_finalize(stmt) }
                sqlite3_bind_int64(stmt, 1, Int64(event.endTs))
                bindU64(stmt, 2, event.totalWanUp)
                sqlite3_bind_double(stmt, 3, event.peakRateBps)
                sqlite3_bind_int(stmt, 4, event.wasIdle ? 1 : 0)
                bindText(stmt, 5, appsJSON)
                bindText(stmt, 6, destsJSON)
                bindText(stmt, 7, seriesJSON)
                sqlite3_bind_int64(stmt, 8, event.id)
                guard sqlite3_step(stmt) == SQLITE_DONE else { return -1 }
                return event.id
            } else {
                let sql = """
                INSERT INTO upload_events (location_id, start_ts, end_ts, total_wan_up, peak_rate_bps, was_idle, top_apps_json, top_dests_json, series_json)
                VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9);
                """
                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return -1 }
                defer { sqlite3_finalize(stmt) }
                bindText(stmt, 1, event.locationId)
                sqlite3_bind_int64(stmt, 2, Int64(event.startTs))
                sqlite3_bind_int64(stmt, 3, Int64(event.endTs))
                bindU64(stmt, 4, event.totalWanUp)
                sqlite3_bind_double(stmt, 5, event.peakRateBps)
                sqlite3_bind_int(stmt, 6, event.wasIdle ? 1 : 0)
                bindText(stmt, 7, appsJSON)
                bindText(stmt, 8, destsJSON)
                bindText(stmt, 9, seriesJSON)
                guard sqlite3_step(stmt) == SQLITE_DONE else { return -1 }
                return sqlite3_last_insert_rowid(db)
            }
        }
    }

    func pruneOldRecords() {
        queue.async { [weak self] in
            guard let self else { return }
            self.pruneExpiredData(now: Date())
            self.execRaw("PRAGMA wal_checkpoint(PASSIVE);")
            self.execRaw("PRAGMA optimize;")
        }
    }

    /// 合并同一物理接口与名称下网关 MAC 尚未填入的重复位置行（全参数化绑定 + 严格事务校验，任意一步失败立即回滚，绝不误删源数据）
    private func mergeDuplicateBlankLocationsRaw() {
        guard let db else { return }
        let allLocs = queryAllLocationsRaw().sorted { $0.createdTs < $1.createdTs }
        guard allLocs.count > 1 else { return }

        var canonicalByGroup: [String: NetworkLocationRecord] = [:]
        var duplicatesToMerge: [(dupId: String, targetId: String)] = []

        for loc in allLocs {
            let groupKey = "\(loc.interfaceName)|\(loc.ssid)|\(loc.name)"
            if let primary = canonicalByGroup[groupKey] {
                if loc.gatewayMAC.isEmpty || primary.gatewayMAC.isEmpty || loc.gatewayMAC == primary.gatewayMAC {
                    duplicatesToMerge.append((loc.locationId, primary.locationId))
                }
            } else {
                canonicalByGroup[groupKey] = loc
            }
        }
        guard !duplicatesToMerge.isEmpty else { return }

        guard execCheckedRaw("BEGIN IMMEDIATE TRANSACTION;") else { return }
        var ok = true

        for pair in duplicatesToMerge where ok {
            let dup = pair.dupId
            let target = pair.targetId

            // 1. samples_minute
            var s1: OpaquePointer?
            if sqlite3_prepare_v2(db, "SELECT ts, wan_up, wan_down, lan_up, lan_down, total_up, total_down, idle_wan_up, idle_wan_down FROM samples_minute WHERE location_id = ?1;", -1, &s1, nil) == SQLITE_OK {
                bindText(s1, 1, dup)
                var rows: [(Int, TrafficBucket)] = []
                var rc = sqlite3_step(s1)
                while rc == SQLITE_ROW {
                    rows.append((Int(sqlite3_column_int64(s1, 0)), TrafficBucket(
                        wanUp: colU64(s1, 1), wanDown: colU64(s1, 2), lanUp: colU64(s1, 3), lanDown: colU64(s1, 4),
                        totalUp: colU64(s1, 5), totalDown: colU64(s1, 6), idleWanUp: colU64(s1, 7), idleWanDown: colU64(s1, 8)
                    )))
                    rc = sqlite3_step(s1)
                }
                sqlite3_finalize(s1)
                ok = ok && (rc == SQLITE_DONE)
                for (ts, b) in rows where ok {
                    ok = upsertSampleMinuteRaw(ts: ts, locationId: target, bucket: b)
                }
            } else {
                ok = false
            }
            if ok {
                ok = execParameterizedRaw("DELETE FROM samples_minute WHERE location_id = ?1;", params: [dup])
            }

            // 2. totals_hour
            if ok {
                var s2: OpaquePointer?
                if sqlite3_prepare_v2(db, "SELECT hour_ts, wan_up, wan_down, lan_up, lan_down, total_up, total_down, idle_wan_up, idle_wan_down FROM totals_hour WHERE location_id = ?1;", -1, &s2, nil) == SQLITE_OK {
                    bindText(s2, 1, dup)
                    var rows: [(Int, TrafficBucket)] = []
                    var rc = sqlite3_step(s2)
                    while rc == SQLITE_ROW {
                        rows.append((Int(sqlite3_column_int64(s2, 0)), TrafficBucket(
                            wanUp: colU64(s2, 1), wanDown: colU64(s2, 2), lanUp: colU64(s2, 3), lanDown: colU64(s2, 4),
                            totalUp: colU64(s2, 5), totalDown: colU64(s2, 6), idleWanUp: colU64(s2, 7), idleWanDown: colU64(s2, 8)
                        )))
                        rc = sqlite3_step(s2)
                    }
                    sqlite3_finalize(s2)
                    ok = ok && (rc == SQLITE_DONE)
                    for (h, b) in rows where ok {
                        ok = upsertTotalsHourRaw(hourTs: h, locationId: target, bucket: b)
                    }
                } else {
                    ok = false
                }
            }
            if ok {
                ok = execParameterizedRaw("DELETE FROM totals_hour WHERE location_id = ?1;", params: [dup])
            }

            // 3. usage_hour
            if ok {
                var s3: OpaquePointer?
                if sqlite3_prepare_v2(db, "SELECT hour_ts, process, bundle_id, path, wan_up, wan_down, lan_up, lan_down, idle_wan_up FROM usage_hour WHERE location_id = ?1;", -1, &s3, nil) == SQLITE_OK {
                    bindText(s3, 1, dup)
                    var rows: [(Int, ProcessDeltaRecord)] = []
                    var rc = sqlite3_step(s3)
                    while rc == SQLITE_ROW {
                        rows.append((Int(sqlite3_column_int64(s3, 0)), ProcessDeltaRecord(
                            process: colText(s3, 1), bundleId: colText(s3, 2), path: colText(s3, 3),
                            wanUp: colU64(s3, 4), wanDown: colU64(s3, 5), lanUp: colU64(s3, 6), lanDown: colU64(s3, 7), idleWanUp: colU64(s3, 8)
                        )))
                        rc = sqlite3_step(s3)
                    }
                    sqlite3_finalize(s3)
                    ok = ok && (rc == SQLITE_DONE)
                    for (h, rec) in rows where ok {
                        ok = upsertUsageHourRaw(hourTs: h, locationId: target, rec: rec)
                    }
                } else {
                    ok = false
                }
            }
            if ok {
                ok = execParameterizedRaw("DELETE FROM usage_hour WHERE location_id = ?1;", params: [dup])
            }

            // 4. proxy_attribution_hour
            if ok {
                var s4: OpaquePointer?
                if sqlite3_prepare_v2(db, "SELECT hour_ts, proxy_process, app_process, bundle_id, path, est_wan_up, est_wan_down, est_idle_wan_up FROM proxy_attribution_hour WHERE location_id = ?1;", -1, &s4, nil) == SQLITE_OK {
                    bindText(s4, 1, dup)
                    var rows: [(Int, ProxyAttributionRecord)] = []
                    var rc = sqlite3_step(s4)
                    while rc == SQLITE_ROW {
                        rows.append((Int(sqlite3_column_int64(s4, 0)), ProxyAttributionRecord(
                            proxyProcess: colText(s4, 1), appProcess: colText(s4, 2), bundleId: colText(s4, 3), path: colText(s4, 4),
                            estWanUp: colU64(s4, 5), estWanDown: colU64(s4, 6), estIdleWanUp: colU64(s4, 7)
                        )))
                        rc = sqlite3_step(s4)
                    }
                    sqlite3_finalize(s4)
                    ok = ok && (rc == SQLITE_DONE)
                    for (h, rec) in rows where ok {
                        ok = upsertProxyAttributionHourRaw(hourTs: h, locationId: target, rec: rec)
                    }
                } else {
                    ok = false
                }
            }
            if ok {
                ok = execParameterizedRaw("DELETE FROM proxy_attribution_hour WHERE location_id = ?1;", params: [dup])
            }

            // 5. destinations_hour
            if ok {
                var s5: OpaquePointer?
                if sqlite3_prepare_v2(db, "SELECT hour_ts, dest_key, service_name, is_proxied, app_process, bundle_id, wan_up, wan_down, last_seen_ts FROM destinations_hour WHERE location_id = ?1;", -1, &s5, nil) == SQLITE_OK {
                    bindText(s5, 1, dup)
                    var rows: [(Int, DestinationDeltaRecord)] = []
                    var rc = sqlite3_step(s5)
                    while rc == SQLITE_ROW {
                        rows.append((Int(sqlite3_column_int64(s5, 0)), DestinationDeltaRecord(
                            destKey: colText(s5, 1), serviceName: colText(s5, 2), isProxied: sqlite3_column_int(s5, 3) != 0,
                            appProcess: colText(s5, 4), bundleId: colText(s5, 5), wanUp: colU64(s5, 6), wanDown: colU64(s5, 7),
                            seenTs: Int(sqlite3_column_int64(s5, 8))
                        )))
                        rc = sqlite3_step(s5)
                    }
                    sqlite3_finalize(s5)
                    ok = ok && (rc == SQLITE_DONE)
                    for (h, rec) in rows where ok {
                        ok = upsertDestinationHourRaw(hourTs: h, locationId: target, rec: rec)
                    }
                } else {
                    ok = false
                }
            }
            if ok {
                ok = execParameterizedRaw("DELETE FROM destinations_hour WHERE location_id = ?1;", params: [dup])
            }

            // 6. upload_events & locations
            if ok {
                ok = execParameterizedRaw("UPDATE upload_events SET location_id = ?1 WHERE location_id = ?2;", params: [target, dup])
            }
            if ok {
                ok = execParameterizedRaw("DELETE FROM locations WHERE location_id = ?1;", params: [dup])
            }
        }

        if ok && execCheckedRaw("COMMIT;") {
            return
        } else {
            execRaw("ROLLBACK;")
        }
    }

    private func cleanupNonPublicDestinationsRaw() {
        execRaw("""
        DELETE FROM destinations_hour
        WHERE dest_key LIKE 'fe80:%'
           OR dest_key LIKE 'fc%:%'
           OR dest_key LIKE 'fd%:%'
           OR dest_key LIKE 'ff%:%'
           OR dest_key LIKE '127.%'
           OR dest_key LIKE '169.254.%'
           OR dest_key LIKE '10.%'
           OR dest_key LIKE '192.168.%'
           OR (app_process IN ('replicatord', 'rapportd', 'sharingd', 'mDNSResponder') AND dest_key LIKE '%::/48');
        """)
    }

    private func pruneFragmentedProxyDestinationsRaw() {
        execRaw("""
        DELETE FROM destinations_hour
        WHERE is_proxied = 1 AND (wan_up + wan_down) < 1024;
        """)
    }

    private static func isExcludedDestinationKey(_ destKey: String) -> Bool {
        let lower = destKey.lowercased()
        if lower.hasPrefix("2001:2:")
            || lower.hasPrefix("fdfe:dcba:")
            || lower.hasPrefix("fe80:")
            || lower.hasPrefix("fc") && lower.contains(":")
            || lower.hasPrefix("fd") && lower.contains(":")
            || lower.hasPrefix("ff") && lower.contains(":")
            || lower.hasPrefix("::1")
            || lower.hasPrefix("198.18.")
            || lower.hasPrefix("198.19.")
            || lower.hasPrefix("127.")
            || lower.hasPrefix("10.")
            || lower.hasPrefix("192.168.")
            || lower.hasPrefix("169.254.") {
            return true
        }
        return false
    }

    private func pruneExpiredData(now: Date) {
        let nowTs = Int(now.timeIntervalSince1970)
        let minCutoff = nowTs - 7 * 86400
        let hourCutoff = nowTs - 400 * 86400
        execRaw("DELETE FROM samples_minute WHERE ts < \(minCutoff);")
        execRaw("DELETE FROM usage_hour WHERE hour_ts < \(hourCutoff);")
        execRaw("DELETE FROM proxy_attribution_hour WHERE hour_ts < \(hourCutoff);")
        execRaw("DELETE FROM destinations_hour WHERE hour_ts < \(hourCutoff);")
        execRaw("DELETE FROM upload_events WHERE start_ts < \(hourCutoff);")
        execRaw("DELETE FROM totals_hour WHERE hour_ts < \(hourCutoff);")
    }

    // MARK: - Meta & Settings

    func getMeta(_ key: String) -> String? {
        getMetaRaw(key)
    }

    func setMeta(_ key: String, _ value: String) {
        if DispatchQueue.getSpecific(key: Self.onWriteQueueKey) == true {
            setMetaRaw(key, value)
        } else {
            queue.async { [weak self] in
                self?.setMetaRaw(key, value)
            }
        }
    }

    func loadFiredQuotaCategories() -> Set<String> {
        withReadConnection([]) { db in
            let prefix = "quota_fired_"
            let sql = "SELECT key FROM meta WHERE key LIKE 'quota_fired_%';"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
            defer { sqlite3_finalize(stmt) }
            var out = Set<String>()
            while sqlite3_step(stmt) == SQLITE_ROW {
                let fullKey = colText(stmt, 0)
                if fullKey.hasPrefix(prefix) {
                    out.insert(String(fullKey.dropFirst(prefix.count)))
                }
            }
            return out
        }
    }

    func clearFiredQuotaAlertsAsync() {
        queue.async { [weak self] in
            self?.execRaw("DELETE FROM meta WHERE key LIKE 'quota_fired_%';")
        }
    }

    func getMetaStringAsync(_ key: String, completion: @escaping @MainActor @Sendable (String?) -> Void) {
        readQueue.async { [weak self] in
            let v = self?.getMetaRaw(key)
            DispatchQueue.main.async { completion(v) }
        }
    }

    func setMetaStringAsync(_ key: String, _ value: String) {
        queue.async { [weak self] in
            self?.setMetaRaw(key, value)
        }
    }

    func loadBaseline() -> (bootTime: Int, ifLast: [String: [UInt64]], since: Date, lastLocationId: String?) {
        queue.sync {
            let bt = Int(getMetaRaw("boot_time") ?? "0") ?? 0
            var ifLast: [String: [UInt64]] = [:]
            if let s = getMetaRaw("if_last"), let d = s.data(using: .utf8),
               let parsed = try? JSONDecoder().decode([String: [UInt64]].self, from: d) {
                ifLast = parsed
            }
            let lastLoc = getMetaRaw("last_location_id")
            let nowTs = Int(Date().timeIntervalSince1970)
            var sinceTs: Int
            if let existing = getMetaRaw("since_ts"), let v = Int(existing), v > 0 {
                sinceTs = v
            } else {
                sinceTs = nowTs
            }

            if getMetaRaw("user_cleared_at") == nil,
               FileManager.default.fileExists(atPath: Self.legacyStatsURL.path),
               let data = try? Data(contentsOf: Self.legacyStatsURL) {
                let dec = JSONDecoder()
                dec.dateDecodingStrategy = .iso8601
                if let legacy = try? dec.decode(LegacyStoreData.self, from: data),
                   let legacySince = legacy.since {
                    let legacyTs = Int(legacySince.timeIntervalSince1970)
                    if legacyTs > 0 {
                        sinceTs = legacyTs
                    }
                }
            }

            setMetaRaw("since_ts", String(sinceTs))
            return (bt, ifLast, Date(timeIntervalSince1970: TimeInterval(sinceTs)), lastLoc)
        }
    }

    func loadSettings() -> AppSettingsData {
        queue.sync {
            guard let s = getMetaRaw("settings_v2"),
                  let d = s.data(using: .utf8),
                  let decoded = try? JSONDecoder().decode(AppSettingsData.self, from: d) else {
                return AppSettingsData()
            }
            return decoded
        }
    }

    func saveSettings(_ settings: AppSettingsData) {
        queue.async { [weak self] in
            guard let self,
                  let d = try? JSONEncoder().encode(settings),
                  let s = String(data: d, encoding: .utf8) else { return }
            self.setMetaRaw("settings_v2", s)
        }
    }

    @discardableResult
    func resetAllTrafficData(currentBootTime: Int, currentIfLast: [String: [UInt64]]) -> Bool {
        queue.sync {
            let nowStr = String(Int(Date().timeIntervalSince1970))
            guard execCheckedRaw("BEGIN IMMEDIATE TRANSACTION;") else { return false }
            let ok = execCheckedRaw("DELETE FROM samples_minute;")
                && execCheckedRaw("DELETE FROM usage_hour;")
                && execCheckedRaw("DELETE FROM proxy_attribution_hour;")
                && execCheckedRaw("DELETE FROM destinations_hour;")
                && execCheckedRaw("DELETE FROM upload_events;")
                && execCheckedRaw("DELETE FROM totals_hour;")
                && execCheckedRaw("DELETE FROM meta WHERE key LIKE 'quota_fired_%';")
                && setMetaCheckedRaw("since_ts", nowStr)
                && setMetaCheckedRaw("user_cleared_at", nowStr)
                && setMetaCheckedRaw("boot_time", String(currentBootTime))
                && setMetaCheckedRaw("migrated_v1_stats_json", "1")
            var metaOK = ok
            if metaOK, let d = try? JSONEncoder().encode(currentIfLast),
               let s = String(data: d, encoding: .utf8) {
                metaOK = setMetaCheckedRaw("if_last", s)
            }
            if metaOK && execCheckedRaw("COMMIT;") {
                invalidateHistoricalBaseline()
                execRaw("PRAGMA wal_checkpoint(TRUNCATE);")
                return true
            } else {
                execRaw("ROLLBACK;")
                return false
            }
        }
    }

    // MARK: - Async Non-Blocking Queries (Incremental 30s Refresh — V8)

    struct AggregatedDashboardDBSnapshot: Sendable {
        let dayKey: String
        let locations: [NetworkLocationRecord]
        let todayBase: TrafficBucket
        let todayProcsBase: [AppUsageRow]
        let todayProxyAttrBase: [ProxyAttributionRow]
        let yesterdaySamePeriod: TrafficBucket
        let monthBase: TrafficBucket
        let cycleBase: TrafficBucket
        let last7DaysBase: TrafficBucket
        let last30DaysBase: TrafficBucket
        let todayHourlyMap: [Int: TrafficBucket]
        let monthHourlyMap: [Int: TrafficBucket]
        let prior7DaysAvgWanUp: UInt64
        let prior7DaysAvgWanDown: UInt64
        let prior7DaysActiveDays: Int
        let prior7DaysUploadAppNames: Set<String>
        let prior7DaysTrafficApps: TrafficAppHistory?
        let todayEventsCount: Int
        let todayDestinationsCount: Int
    }

    /// 智能提醒是全局开关，不随面板的网络筛选改变。历史包括仅下载及经代理联网的应用。
    private func queryTrafficAppHistory(from start: Int, to end: Int) -> TrafficAppHistory? {
        withReadConnection(nil) { db in
            let sql = """
            SELECT process, bundle_id FROM usage_hour
            WHERE hour_ts >= ?1 AND hour_ts < ?2 AND (wan_up > 0 OR wan_down > 0)
            UNION
            SELECT app_process, bundle_id FROM proxy_attribution_hour
            WHERE hour_ts >= ?1 AND hour_ts < ?2 AND (est_wan_up > 0 OR est_wan_down > 0)
                AND app_process <> '__proxy_direct__';
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, Int64(start))
            sqlite3_bind_int64(stmt, 2, Int64(end))
            var history = TrafficAppHistory()
            var rc = sqlite3_step(stmt)
            while rc == SQLITE_ROW {
                history.insert(process: colText(stmt, 0), bundleId: colText(stmt, 1))
                rc = sqlite3_step(stmt)
            }
            return rc == SQLITE_DONE ? history : nil
        }
    }

    func fetchDashboardSnapshotAsync(
        now: Date = Date(),
        billingStartDay: Int,
        locationFilter: LocationFilterSelection,
        categoryOverrides: [String: AppCategory],
        completion: @escaping @MainActor @Sendable (AggregatedDashboardDBSnapshot) -> Void
    ) {
        readQueue.async { [weak self] in
            autoreleasepool {
                guard let self else { return }
                let cal = Calendar.autoupdatingCurrent
                let dayKey = Fmt.dayKeyFormatter.string(from: now)
                let todayStart = TimeBucket.startOfDay(now, calendar: cal)
                let todayEnd = TimeBucket.endOfDay(now, calendar: cal)
                let curHourTs = TimeBucket.startOfHour(now, calendar: cal)
                let curMinuteBucket = Int(now.timeIntervalSince1970) / 60
                let clearedStamp = "\(self.getMetaRaw("user_cleared_at") ?? "")|\(curMinuteBucket)"

                let cacheKey = HistoricalBaselineCacheKey(
                    dayKey: dayKey,
                    todayStart: todayStart,
                    currentHourTs: curHourTs,
                    billingStartDay: billingStartDay,
                    locationFilter: locationFilter,
                    categoryOverrides: categoryOverrides,
                    clearedStamp: clearedStamp
                )

                self.baselineCacheLock.lock()
                let existingCached = self.baselineCache
                let revision = self.baselineRevision
                self.baselineCacheLock.unlock()

                let hist: HistoricalBaselineCacheValue
                if let cached = existingCached, cached.key == cacheKey {
                    hist = cached
                } else {
                    var ySame = TrafficBucket()
                    if let yDate = cal.date(byAdding: .day, value: -1, to: now) {
                        let yStart = TimeBucket.startOfDay(yDate, calendar: cal)
                        let yCurHourTs = TimeBucket.startOfHour(yDate, calendar: cal)
                        if yCurHourTs > yStart {
                            ySame = self.queryTotalsRaw(from: yStart, to: yCurHourTs, locationFilter: locationFilter)
                        }
                        // 对当前未满整点的分钟级进度联合查询 samples_minute：整分钟精确累加 + 当前分钟按秒占比折算，缓存粒度对齐 1 分钟
                        let yExactNowTs = Int(yDate.timeIntervalSince1970)
                        let yMinuteFloor = TimeBucket.startOfMinute(yDate)
                        if yMinuteFloor > yCurHourTs {
                            let fullMins = self.queryMinutesTotalsRaw(from: yCurHourTs, to: yMinuteFloor, locationFilter: locationFilter)
                            ySame.add(fullMins)
                        }
                        let secIntoMinute = max(0, yExactNowTs - yMinuteFloor)
                        if secIntoMinute > 0 && yMinuteFloor >= yCurHourTs {
                            let curMin = self.queryMinutesTotalsRaw(from: yMinuteFloor, to: yMinuteFloor + 60, locationFilter: locationFilter)
                            let frac = min(1.0, Double(secIntoMinute) / 60.0)
                            ySame.add(TrafficBucket(
                                wanUp: UInt64(Double(curMin.wanUp) * frac),
                                wanDown: UInt64(Double(curMin.wanDown) * frac),
                                lanUp: UInt64(Double(curMin.lanUp) * frac),
                                lanDown: UInt64(Double(curMin.lanDown) * frac),
                                totalUp: UInt64(Double(curMin.totalUp) * frac),
                                totalDown: UInt64(Double(curMin.totalDown) * frac),
                                idleWanUp: UInt64(Double(curMin.idleWanUp) * frac),
                                idleWanDown: UInt64(Double(curMin.idleWanDown) * frac)
                            ))
                        }
                    }

                    let monthRange = TimeBucket.startOfMonth(now, calendar: cal)
                    let mStart = Int(monthRange.start.timeIntervalSince1970)
                    let preTodayMonthHourly = mStart < todayStart
                        ? self.queryHourlyTotalsRaw(from: mStart, to: todayStart, locationFilter: locationFilter)
                        : [:]
                    var preTodayMonthSum = TrafficBucket()
                    for (_, b) in preTodayMonthHourly { preTodayMonthSum.add(b) }

                    let cycleRange = TimeBucket.billingCycleRange(now: now, startDay: billingStartDay, calendar: cal)
                    let cStart = Int(cycleRange.start.timeIntervalSince1970)
                    let preTodayCycleSum = cStart < todayStart
                        ? self.queryTotalsRaw(from: cStart, to: todayStart, locationFilter: locationFilter)
                        : TrafficBucket()

                    let r7Start = cal.date(byAdding: .day, value: -6, to: Date(timeIntervalSince1970: TimeInterval(todayStart))).map { Int($0.timeIntervalSince1970) } ?? (todayStart - 6 * 86400)
                    let preToday7Sum = r7Start < todayStart
                        ? self.queryTotalsRaw(from: r7Start, to: todayStart, locationFilter: locationFilter)
                        : TrafficBucket()

                    let r30Start = cal.date(byAdding: .day, value: -29, to: Date(timeIntervalSince1970: TimeInterval(todayStart))).map { Int($0.timeIntervalSince1970) } ?? (todayStart - 29 * 86400)
                    let preToday30Sum = r30Start < todayStart
                        ? self.queryTotalsRaw(from: r30Start, to: todayStart, locationFilter: locationFilter)
                        : TrafficBucket()

                    let prior7Start = cal.date(byAdding: .day, value: -7, to: Date(timeIntervalSince1970: TimeInterval(todayStart))).map { Int($0.timeIntervalSince1970) } ?? (todayStart - 7 * 86400)
                    let prior7Hourly = self.queryHourlyTotalsRaw(from: prior7Start, to: todayStart, locationFilter: locationFilter)
                    var priorDayMap: [String: UInt64] = [:]
                    var priorDayDownMap: [String: UInt64] = [:]
                    for (hTs, b) in prior7Hourly where (b.totalUp > 0 || b.totalDown > 0) {
                        let dStr = Fmt.dayKeyFormatter.string(from: Date(timeIntervalSince1970: TimeInterval(hTs)))
                        priorDayMap[dStr, default: 0] &+= b.wanUp
                        priorDayDownMap[dStr, default: 0] &+= b.wanDown
                    }
                    let activePriorDays = priorDayMap.count
                    let priorAvg = activePriorDays > 0 ? (priorDayMap.values.reduce(0, &+) / UInt64(activePriorDays)) : 0
                    let priorAvgDown = activePriorDays > 0 ? (priorDayDownMap.values.reduce(0, &+) / UInt64(activePriorDays)) : 0

                    let priorProcs = self.queryAppUsageRaw(from: prior7Start, to: todayStart, locationFilter: locationFilter, categoryOverrides: categoryOverrides)
                    let priorAttrs = self.queryProxyAttributionRaw(from: prior7Start, to: todayStart, locationFilter: locationFilter)
                    let mergedPrior = ProxyAttributionEngine.merge(rawProcs: priorProcs, proxyAttrs: priorAttrs, overrides: categoryOverrides).byUpload
                    var knownNames = Set<String>()
                    for r in priorProcs where r.wanUp > 0 {
                        knownNames.insert(r.displayName)
                        knownNames.insert(r.process)
                        for mp in r.memberProcesses { knownNames.insert(mp) }
                    }
                    for a in priorAttrs where a.estWanUp > 0 && a.appProcess != "__proxy_direct__" {
                        knownNames.insert(a.displayName)
                        knownNames.insert(a.appProcess)
                    }
                    for m in mergedPrior where m.wanUp > 0 {
                        knownNames.insert(m.displayName)
                        knownNames.insert(m.process)
                        for mp in m.memberProcesses { knownNames.insert(mp) }
                    }

                    // 全局应用历史只依赖日界线与历史写入，不必随昨日同期的分钟缓存反复查询。
                    let cachedApps = existingCached?.key.todayStart == todayStart ? existingCached?.prior7DaysTrafficApps : nil
                    let trafficApps = cachedApps ?? self.queryTrafficAppHistory(from: prior7Start, to: todayStart)
                    let computed = HistoricalBaselineCacheValue(
                        key: cacheKey,
                        yesterdaySamePeriod: ySame,
                        preTodayMonthBase: preTodayMonthSum,
                        preTodayCycleBase: preTodayCycleSum,
                        preToday7DaysBase: preToday7Sum,
                        preToday30DaysBase: preToday30Sum,
                        preTodayMonthHourlyMap: preTodayMonthHourly,
                        prior7DaysAvgWanUp: priorAvg,
                        prior7DaysAvgWanDown: priorAvgDown,
                        prior7DaysActiveDays: activePriorDays,
                        prior7DaysUploadAppNames: knownNames,
                        prior7DaysTrafficApps: trafficApps
                    )
                    self.baselineCacheLock.lock()
                    if self.baselineRevision == revision { self.baselineCache = computed }
                    self.baselineCacheLock.unlock()
                    hist = computed
                }

                // 30 秒增量刷新仅扫描今日区间（最多 24 小时），避免重复全表扫描过去 7~30 天历史
                let locations = self.queryAllLocationsRaw()
                let todayHourly = self.queryHourlyTotalsRaw(from: todayStart, to: todayEnd, locationFilter: locationFilter)
                var todayBase = TrafficBucket()
                for (_, b) in todayHourly { todayBase.add(b) }

                let todayProcsBase = self.queryAppUsageRaw(from: todayStart, to: todayEnd, locationFilter: locationFilter, categoryOverrides: categoryOverrides)
                let todayProxyAttrBase = self.queryProxyAttributionRaw(from: todayStart, to: todayEnd, locationFilter: locationFilter)

                var monthBase = hist.preTodayMonthBase
                monthBase.add(todayBase)

                var cycleBase = hist.preTodayCycleBase
                cycleBase.add(todayBase)

                var last7Base = hist.preToday7DaysBase
                last7Base.add(todayBase)

                var last30Base = hist.preToday30DaysBase
                last30Base.add(todayBase)

                var monthHourly = hist.preTodayMonthHourlyMap
                for (h, b) in todayHourly { monthHourly[h] = b }

                let todayEventsCount = self.queryUploadEventsCountRaw(from: todayStart, to: todayEnd, locationFilter: locationFilter)
                let todayDestinationsCount = self.queryDestinationsCountRaw(from: todayStart, to: todayEnd, locationFilter: locationFilter)

                let snap = AggregatedDashboardDBSnapshot(
                    dayKey: dayKey,
                    locations: locations,
                    todayBase: todayBase,
                    todayProcsBase: todayProcsBase,
                    todayProxyAttrBase: todayProxyAttrBase,
                    yesterdaySamePeriod: hist.yesterdaySamePeriod,
                    monthBase: monthBase,
                    cycleBase: cycleBase,
                    last7DaysBase: last7Base,
                    last30DaysBase: last30Base,
                    todayHourlyMap: todayHourly,
                    monthHourlyMap: monthHourly,
                    prior7DaysAvgWanUp: hist.prior7DaysAvgWanUp,
                    prior7DaysAvgWanDown: hist.prior7DaysAvgWanDown,
                    prior7DaysActiveDays: hist.prior7DaysActiveDays,
                    prior7DaysUploadAppNames: hist.prior7DaysUploadAppNames,
                    prior7DaysTrafficApps: hist.prior7DaysTrafficApps,
                    todayEventsCount: todayEventsCount,
                    todayDestinationsCount: todayDestinationsCount
                )
                DispatchQueue.main.async {
                    completion(snap)
                }
            }
        }
    }

    func queryAppUsageWithProxyAsync(
        from startTs: Int,
        to endTs: Int,
        locationFilter: LocationFilterSelection,
        categoryOverrides: [String: AppCategory],
        completion: @escaping @MainActor @Sendable ([AppUsageRow], [ProxyAttributionRow]) -> Void
    ) {
        readQueue.async { [weak self] in
            let rows = self?.queryAppUsageRaw(from: startTs, to: endTs, locationFilter: locationFilter, categoryOverrides: categoryOverrides) ?? []
            let attrs = self?.queryProxyAttributionRaw(from: startTs, to: endTs, locationFilter: locationFilter) ?? []
            DispatchQueue.main.async { completion(rows, attrs) }
        }
    }

    func querySingleAppHourlyAsync(
        processes: [String],
        from startTs: Int,
        to endTs: Int,
        locationFilter: LocationFilterSelection,
        includeProxyAttribution: Bool = true,
        parentProxy: String? = nil,
        completion: @escaping @MainActor @Sendable ([Int: TrafficBucket]) -> Void
    ) {
        readQueue.async { [weak self] in
            let merged = self?.querySingleAppHourlyRaw(
                processes: processes,
                from: startTs,
                to: endTs,
                locationFilter: locationFilter,
                includeProxyAttribution: includeProxyAttribution,
                parentProxy: parentProxy
            ) ?? [:]
            DispatchQueue.main.async { completion(merged) }
        }
    }

    func queryHourlyTotalsAsync(
        from startTs: Int,
        to endTs: Int,
        locationFilter: LocationFilterSelection,
        completion: @escaping @MainActor @Sendable ([Int: TrafficBucket]) -> Void
    ) {
        readQueue.async { [weak self] in
            let map = self?.queryHourlyTotalsRaw(from: startTs, to: endTs, locationFilter: locationFilter) ?? [:]
            DispatchQueue.main.async { completion(map) }
        }
    }

    func queryUploadEventsAsync(
        from startTs: Int,
        to endTs: Int,
        locationFilter: LocationFilterSelection,
        completion: @escaping @MainActor @Sendable ([UploadEventRecord]) -> Void
    ) {
        readQueue.async { [weak self] in
            let list = self?.queryUploadEventsRaw(from: startTs, to: endTs, locationFilter: locationFilter) ?? []
            DispatchQueue.main.async { completion(list) }
        }
    }

    func queryDestinationsAsync(
        from startTs: Int,
        to endTs: Int,
        locationFilter: LocationFilterSelection,
        completion: @escaping @MainActor @Sendable ([DestinationSummaryRow]) -> Void
    ) {
        readQueue.async { [weak self] in
            let list = self?.queryDestinationsRaw(from: startTs, to: endTs, locationFilter: locationFilter) ?? []
            DispatchQueue.main.async { completion(list) }
        }
    }

    /// 单站点/域名分小时公网上传与下载时序查询（支持精确域名或主域名后缀匹配）
    func queryDestinationHourlySeriesAsync(
        domainPattern: String,
        from startTs: Int,
        to endTs: Int,
        locationFilter: LocationFilterSelection,
        calendar: Calendar = .autoupdatingCurrent,
        completion: @escaping @MainActor @Sendable ([DestinationHourlyPoint], [DestinationAppSlice]) -> Void
    ) {
        let clean = domainPattern.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !clean.isEmpty, endTs > startTs else {
            DispatchQueue.main.async { completion([], []) }
            return
        }
        readQueue.async { [weak self] in
            guard let self else { return }
            let through = min(endTs, Int(Date().timeIntervalSince1970) + 1)
            let (points, apps): ([DestinationHourlyPoint], [DestinationAppSlice]) = self.withReadSnapshot {
                let points = self.queryDestinationHourlyRaw(domain: clean, from: startTs, to: through,
                                                            locationFilter: locationFilter, calendar: calendar)
                let apps = self.queryDestinationAppsRaw(domain: clean, from: startTs, to: through, locationFilter: locationFilter)
                return (points, apps)
            } ?? ([], [])
            DispatchQueue.main.async { completion(points, apps) }
        }
    }

    private func queryDestinationHourlyRaw(
        domain: String,
        from startTs: Int,
        to endTs: Int,
        locationFilter: LocationFilterSelection,
        calendar: Calendar
    ) -> [DestinationHourlyPoint] {
        withReadConnection([]) { db in
            let locCond = locationSQLClause(for: locationFilter)
            let paramDomainIdx: Int32 = locCond.bindLoc == nil ? 3 : 4
            let paramWildIdx: Int32 = paramDomainIdx + 1
            let paramProxyIdx1: Int32 = paramDomainIdx + 2
            let paramProxyIdx2: Int32 = paramDomainIdx + 3
            let sql = """
            SELECT hour_ts, COALESCE(SUM(wan_up),0), COALESCE(SUM(wan_down),0)
            FROM destinations_hour
            WHERE hour_ts >= ?1 AND hour_ts < ?2 AND \(locCond.clause)
              AND (LOWER(dest_key) = ?\(paramDomainIdx) OR LOWER(dest_key) LIKE ?\(paramWildIdx)
                   OR LOWER(dest_key) = ?\(paramProxyIdx1) OR LOWER(dest_key) = ?\(paramProxyIdx2))
            GROUP BY hour_ts
            ORDER BY hour_ts ASC;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, Int64(startTs))
            sqlite3_bind_int64(stmt, 2, Int64(endTs))
            if let loc = locCond.bindLoc { bindText(stmt, 3, loc) }
            bindText(stmt, paramDomainIdx, domain)
            bindText(stmt, paramWildIdx, "%.\(domain)")
            bindText(stmt, paramProxyIdx1, "\(domain) (代理节点)")
            bindText(stmt, paramProxyIdx2, "\(domain)(代理节点)")
            var out = TimeBucket.hourStarts(from: startTs, to: endTs, calendar: calendar).map {
                DestinationHourlyPoint(hourTs: $0, wanUp: 0, wanDown: 0)
            }
            guard !out.isEmpty else { return [] }
            // SQL 已按时间升序。同一时间段内可能含有在其他时区写入的不同小时键。
            var index = 0
            while sqlite3_step(stmt) == SQLITE_ROW {
                let h = Int(sqlite3_column_int64(stmt, 0))
                while index + 1 < out.count && out[index + 1].hourTs <= h { index += 1 }
                let previous = out[index]
                out[index] = DestinationHourlyPoint(hourTs: previous.hourTs,
                    wanUp: previous.wanUp &+ colU64(stmt, 1), wanDown: previous.wanDown &+ colU64(stmt, 2))
            }
            return out
        }
    }

    private func queryDestinationAppsRaw(
        domain: String,
        from startTs: Int,
        to endTs: Int,
        locationFilter: LocationFilterSelection
    ) -> [DestinationAppSlice] {
        withReadConnection([]) { db in
            let locCond = locationSQLClause(for: locationFilter)
            let paramDomainIdx: Int32 = locCond.bindLoc == nil ? 3 : 4
            let paramWildIdx: Int32 = paramDomainIdx + 1
            let paramProxyIdx1: Int32 = paramDomainIdx + 2
            let paramProxyIdx2: Int32 = paramDomainIdx + 3
            let sql = """
            SELECT app_process, MAX(bundle_id), COALESCE(SUM(wan_up),0) AS u, COALESCE(SUM(wan_down),0) AS d
            FROM destinations_hour
            WHERE hour_ts >= ?1 AND hour_ts < ?2 AND \(locCond.clause)
              AND (LOWER(dest_key) = ?\(paramDomainIdx) OR LOWER(dest_key) LIKE ?\(paramWildIdx)
                   OR LOWER(dest_key) = ?\(paramProxyIdx1) OR LOWER(dest_key) = ?\(paramProxyIdx2))
            GROUP BY app_process
            ORDER BY (u + d) DESC
            LIMIT 20;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, Int64(startTs))
            sqlite3_bind_int64(stmt, 2, Int64(endTs))
            if let loc = locCond.bindLoc { bindText(stmt, 3, loc) }
            bindText(stmt, paramDomainIdx, domain)
            bindText(stmt, paramWildIdx, "%.\(domain)")
            bindText(stmt, paramProxyIdx1, "\(domain) (代理节点)")
            bindText(stmt, paramProxyIdx2, "\(domain)(代理节点)")
            var out: [DestinationAppSlice] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                let proc = colText(stmt, 0)
                let bid = colText(stmt, 1)
                let up = colU64(stmt, 2)
                let down = colU64(stmt, 3)
                out.append(DestinationAppSlice(
                    process: proc,
                    displayName: AppResolver.shared.displayName(for: proc, bundleId: bid, path: ""),
                    bundleId: bid,
                    wanUp: up,
                    wanDown: down
                ))
            }
            return out
        }
    }

    /// A8 最近 4 周 7×24 多维流量热力图查询（同时承载公网↑/↓、空闲↑/↓、局域网↑/↓、接口总计）
    func query4WeekHeatmapAsync(
        now: Date = Date(),
        locationFilter: LocationFilterSelection,
        completion: @escaping @MainActor @Sendable ([HeatmapCell]) -> Void
    ) {
        readQueue.async { [weak self] in
            guard let self else { return }
            let localCal = Calendar.autoupdatingCurrent
            let endTs = TimeBucket.endOfDay(now, calendar: localCal)
            let startTs = localCal.date(byAdding: .day, value: -28, to: Date(timeIntervalSince1970: TimeInterval(endTs))).map { Int($0.timeIntervalSince1970) } ?? (endTs - 28 * 86400)
            let hourlyMap = self.queryHourlyTotalsRaw(from: startTs, to: endTs, locationFilter: locationFilter)
            var cal = Calendar(identifier: .gregorian)
            cal.timeZone = localCal.timeZone
            cal.locale = Locale(identifier: "zh_CN")

            var grid = Array(repeating: TrafficBucket(), count: 7 * 24)
            for (hTs, b) in hourlyMap {
                guard b.wanUp > 0 || b.wanDown > 0 || b.lanUp > 0 || b.lanDown > 0 || b.totalUp > 0 || b.totalDown > 0 else { continue }
                let d = Date(timeIntervalSince1970: TimeInterval(hTs))
                let comps = cal.dateComponents([.weekday, .hour], from: d)
                // Gregorian weekday: 1=Sun, 2=Mon ... 7=Sat -> 转为 0=周一 ... 6=周日
                let wdRaw = comps.weekday ?? 2
                let weekdayIdx = (wdRaw + 5) % 7
                let hrIdx = min(23, max(0, comps.hour ?? 0))
                let capped = TrafficBucket(
                    wanUp: b.totalUp > 0 ? min(b.wanUp, b.totalUp) : b.wanUp,
                    wanDown: b.totalDown > 0 ? min(b.wanDown, b.totalDown) : b.wanDown,
                    lanUp: b.lanUp,
                    lanDown: b.lanDown,
                    totalUp: b.totalUp,
                    totalDown: b.totalDown,
                    idleWanUp: b.idleWanUp,
                    idleWanDown: b.idleWanDown
                )
                grid[weekdayIdx * 24 + hrIdx].add(capped)
            }
            var cells: [HeatmapCell] = []
            cells.reserveCapacity(7 * 24)
            for w in 0..<7 {
                for h in 0..<24 {
                    cells.append(HeatmapCell(weekday: w, hour: h, bucket: grid[w * 24 + h]))
                }
            }
            let immutableCells = cells
            DispatchQueue.main.async { completion(immutableCells) }
        }
    }

    /// 概览页全宽趋势图多跨度查询（1h / 7h 从 samples_minute 聚合，1天 / 7天 / 14天 / 30天从 totals_hour 聚合）
    func queryOverviewTrendSeriesAsync(
        window: OverviewTrendWindow,
        now: Date = Date(),
        locationFilter: LocationFilterSelection,
        completion: @escaping @MainActor @Sendable ([OverviewTrendPoint]) -> Void
    ) {
        readQueue.async { [weak self] in
            guard let self, !window.isLiveRateWindow else {
                DispatchQueue.main.async { completion([]) }
                return
            }
            let cal = Calendar.autoupdatingCurrent
            let stepSec = window.bucketSeconds
            let slots = window.totalSlots
            let out: [OverviewTrendPoint]

            switch window {
            case .h1, .h7:
                let curMinTs = TimeBucket.startOfMinute(now)
                let alignedEnd = (curMinTs / stepSec) * stepSec + stepSec
                let startTs = alignedEnd - slots * stepSec
                let minMap = self.queryMinuteSeriesRaw(from: startTs, to: alignedEnd, locationFilter: locationFilter)
                var buckets: [Int: TrafficBucket] = [:]
                for (mTs, b) in minMap {
                    let slot = startTs + ((max(0, mTs - startTs)) / stepSec) * stepSec
                    buckets[slot, default: TrafficBucket()].add(b)
                }
                var list: [OverviewTrendPoint] = []
                list.reserveCapacity(slots)
                for i in 0..<slots {
                    let sTs = startTs + i * stepSec
                    let eTs = sTs + stepSec
                    let d = Date(timeIntervalSince1970: TimeInterval(sTs))
                    let ed = Date(timeIntervalSince1970: TimeInterval(eTs))
                    let lbl = Fmt.timeHMFormatter.string(from: d)
                    let tip = window == .h1 ? lbl : "\(lbl)–\(Fmt.timeHMFormatter.string(from: ed))"
                    list.append(OverviewTrendPoint(
                        slotTs: sTs,
                        endTs: eTs,
                        label: lbl,
                        tooltipTitle: tip,
                        bucket: buckets[sTs] ?? TrafficBucket()
                    ))
                }
                out = list

            case .d1, .d7:
                let curHourTs = TimeBucket.startOfHour(now, calendar: cal)
                let endTs = curHourTs + 3600
                let startTs = endTs - slots * stepSec
                let hrMap = self.queryHourlyTotalsRaw(from: startTs, to: endTs, locationFilter: locationFilter)
                var buckets: [Int: TrafficBucket] = [:]
                for (hTs, b) in hrMap {
                    let slot = startTs + ((max(0, hTs - startTs)) / stepSec) * stepSec
                    buckets[slot, default: TrafficBucket()].add(b)
                }
                var list: [OverviewTrendPoint] = []
                list.reserveCapacity(slots)
                for i in 0..<slots {
                    let sTs = startTs + i * stepSec
                    let eTs = sTs + stepSec
                    let d = Date(timeIntervalSince1970: TimeInterval(sTs))
                    let lbl = window == .d1
                        ? Fmt.timeHMFormatter.string(from: d)
                        : Fmt.shortStartTimeFormatter.string(from: d)
                    let tip = window == .d1
                        ? Fmt.shortStartTimeFormatter.string(from: d)
                        : "\(Fmt.shortStartTimeFormatter.string(from: d)) (6h)"
                    list.append(OverviewTrendPoint(
                        slotTs: sTs,
                        endTs: eTs,
                        label: lbl,
                        tooltipTitle: tip,
                        bucket: buckets[sTs] ?? TrafficBucket()
                    ))
                }
                out = list

            case .d14, .d30:
                let todayStartDate = cal.startOfDay(for: now)
                let startDayDate = cal.date(byAdding: .day, value: -(slots - 1), to: todayStartDate) ?? todayStartDate
                let startTs = TimeBucket.startOfDay(startDayDate, calendar: cal)
                let endTs = TimeBucket.endOfDay(now, calendar: cal)
                let hrMap = self.queryHourlyTotalsRaw(from: startTs, to: endTs, locationFilter: locationFilter)
                var dayMap: [String: TrafficBucket] = [:]
                for (hTs, b) in hrMap {
                    let k = Fmt.dayKeyFormatter.string(from: Date(timeIntervalSince1970: TimeInterval(hTs)))
                    dayMap[k, default: TrafficBucket()].add(b)
                }
                var list: [OverviewTrendPoint] = []
                list.reserveCapacity(slots)
                var curDate = startDayDate
                for _ in 0..<slots {
                    let k = Fmt.dayKeyFormatter.string(from: curDate)
                    let sTs = TimeBucket.startOfDay(curDate, calendar: cal)
                    let eTs = TimeBucket.endOfDay(curDate, calendar: cal)
                    list.append(OverviewTrendPoint(
                        slotTs: sTs,
                        endTs: eTs,
                        label: String(k.dropFirst(5)),
                        tooltipTitle: k,
                        bucket: dayMap[k] ?? TrafficBucket()
                    ))
                    curDate = cal.date(byAdding: .day, value: 1, to: curDate) ?? curDate.addingTimeInterval(86400)
                }
                out = list

            case .m1, .m5, .m10:
                out = []
            }

            DispatchQueue.main.async { completion(out) }
        }
    }

    /// 让分次查询的汇总、应用和位置明细看到同一份 WAL 快照。
    func withReadSnapshot<T>(_ work: () -> T) -> T? {
        withReadConnection(nil) { db in
            if sqlite3_get_autocommit(db) == 0 { return work() }
            guard sqlite3_exec(db, "BEGIN DEFERRED;", nil, nil, nil) == SQLITE_OK else { return nil }
            let result = work()
            guard sqlite3_exec(db, "COMMIT;", nil, nil, nil) == SQLITE_OK else {
                sqlite3_exec(db, "ROLLBACK;", nil, nil, nil)
                return nil
            }
            return result
        }
    }

    func runExportOnBackgroundQueue<T: Sendable>(
        work: @escaping @Sendable (Database) -> T,
        completion: @escaping @MainActor @Sendable (T) -> Void
    ) {
        readQueue.async { [weak self] in
            guard let self else { return }
            let result = work(self)
            DispatchQueue.main.async { completion(result) }
        }
    }

    // MARK: - 流量时光机（Time Machine）单时段 & 7×24 热力图时段聚合下钻反查

    struct TimeMachineDrilldownSnapshot: Equatable, Sendable {
        let id: String
        let title: String
        let subtitle: String
        var bucket: TrafficBucket
        var topApps: [AppUsageRow]
        var topDestinations: [DestinationSummaryRow]
    }

    func queryTimeMachineSlotAsync(
        slotId: String,
        title: String,
        subtitle: String,
        from startTs: Int,
        to endTs: Int,
        locationFilter: LocationFilterSelection,
        categoryOverrides: [String: AppCategory],
        completion: @escaping @MainActor @Sendable (TimeMachineDrilldownSnapshot) -> Void
    ) {
        readQueue.async { [weak self] in
            guard let self else { return }
            let bucket = self.queryTotalsRaw(from: startTs, to: endTs, locationFilter: locationFilter)
            let rawApps = self.queryAppUsageRaw(from: startTs, to: endTs, locationFilter: locationFilter, categoryOverrides: categoryOverrides)
            let attrs = self.queryProxyAttributionRaw(from: startTs, to: endTs, locationFilter: locationFilter)
            let dests = self.queryDestinationsRaw(from: startTs, to: endTs, locationFilter: locationFilter)
            let mergedApps = Self.mergeProxyIntoRealApps(rawApps: rawApps, proxyAttrs: attrs, overrides: categoryOverrides)

            let snap = TimeMachineDrilldownSnapshot(
                id: slotId,
                title: title,
                subtitle: subtitle,
                bucket: bucket,
                topApps: Array(mergedApps.prefix(8)),
                topDestinations: Array(dests.prefix(6))
            )
            DispatchQueue.main.async { completion(snap) }
        }
    }

    func queryHeatmapCellDrilldownAsync(
        weekday: Int,
        hour: Int,
        weekdayName: String,
        now: Date = Date(),
        locationFilter: LocationFilterSelection,
        categoryOverrides: [String: AppCategory],
        completion: @escaping @MainActor @Sendable (TimeMachineDrilldownSnapshot) -> Void
    ) {
        readQueue.async { [weak self] in
            guard let self else { return }
            let localCal = Calendar.autoupdatingCurrent
            let endTs = TimeBucket.endOfDay(now, calendar: localCal)
            let startTs = localCal.date(byAdding: .day, value: -28, to: Date(timeIntervalSince1970: TimeInterval(endTs))).map { Int($0.timeIntervalSince1970) } ?? (endTs - 28 * 86400)
            var cal = Calendar(identifier: .gregorian)
            cal.timeZone = localCal.timeZone
            cal.locale = Locale(identifier: "zh_CN")

            var matchedHourWindows: [Int] = []
            var cursor = TimeBucket.startOfHour(Date(timeIntervalSince1970: TimeInterval(startTs)), calendar: localCal)
            while cursor < endTs {
                let d = Date(timeIntervalSince1970: TimeInterval(cursor))
                let comps = cal.dateComponents([.weekday, .hour], from: d)
                let wdIdx = ((comps.weekday ?? 2) + 5) % 7
                let hrIdx = comps.hour ?? 0
                if wdIdx == weekday && hrIdx == hour {
                    matchedHourWindows.append(cursor)
                }
                cursor += 3600
            }

            var sumBucket = TrafficBucket()
            var rawAppMap: [String: AppUsageRow] = [:]
            var attrMap: [String: ProxyAttributionRow] = [:]
            var destMap: [String: DestinationSummaryRow] = [:]

            if !matchedHourWindows.isEmpty {
                self.withReadConnection(()) { db in
                    let hourPlaceholders = matchedHourWindows.enumerated().map { "?\($0.offset + 1)" }.joined(separator: ",")
                    let locParamIdx = Int32(matchedHourWindows.count + 1)
                    let locCond = self.locationSQLClause(for: locationFilter, paramIndex: locParamIdx)
                    let pLocCond = self.locationSQLClause(for: locationFilter, paramIndex: locParamIdx, columnName: "p.location_id")

                    func bindHoursAndLoc(_ stmt: OpaquePointer?, locVal: String?) {
                        for (i, hTs) in matchedHourWindows.enumerated() {
                            sqlite3_bind_int64(stmt, Int32(i + 1), Int64(hTs))
                        }
                        if let loc = locVal {
                            self.bindText(stmt, locParamIdx, loc)
                        }
                    }

                    // 1. 一次查询聚合全部匹配整点的 totals_hour
                    let totSQL = """
                    SELECT COALESCE(SUM(wan_up),0), COALESCE(SUM(wan_down),0),
                           COALESCE(SUM(lan_up),0), COALESCE(SUM(lan_down),0),
                           COALESCE(SUM(total_up),0), COALESCE(SUM(total_down),0),
                           COALESCE(SUM(idle_wan_up),0), COALESCE(SUM(idle_wan_down),0)
                    FROM totals_hour
                    WHERE hour_ts IN (\(hourPlaceholders)) AND \(locCond.clause);
                    """
                    var totStmt: OpaquePointer?
                    if sqlite3_prepare_v2(db, totSQL, -1, &totStmt, nil) == SQLITE_OK {
                        bindHoursAndLoc(totStmt, locVal: locCond.bindLoc)
                        if sqlite3_step(totStmt) == SQLITE_ROW {
                            sumBucket = TrafficBucket(
                                wanUp: self.colU64(totStmt, 0),
                                wanDown: self.colU64(totStmt, 1),
                                lanUp: self.colU64(totStmt, 2),
                                lanDown: self.colU64(totStmt, 3),
                                totalUp: self.colU64(totStmt, 4),
                                totalDown: self.colU64(totStmt, 5),
                                idleWanUp: self.colU64(totStmt, 6),
                                idleWanDown: self.colU64(totStmt, 7)
                            )
                        }
                    }
                    sqlite3_finalize(totStmt)

                    // 2. 一次查询聚合全部匹配整点的 usage_hour
                    let appSQL = """
                    SELECT process, MAX(bundle_id), MAX(path),
                           COALESCE(SUM(wan_up),0), COALESCE(SUM(wan_down),0),
                           COALESCE(SUM(lan_up),0), COALESCE(SUM(lan_down),0),
                           COALESCE(SUM(idle_wan_up),0)
                    FROM usage_hour
                    WHERE hour_ts IN (\(hourPlaceholders)) AND \(locCond.clause)
                    GROUP BY process;
                    """
                    var appStmt: OpaquePointer?
                    if sqlite3_prepare_v2(db, appSQL, -1, &appStmt, nil) == SQLITE_OK {
                        bindHoursAndLoc(appStmt, locVal: locCond.bindLoc)
                        while sqlite3_step(appStmt) == SQLITE_ROW {
                            let proc = self.colText(appStmt, 0)
                            let bid = self.colText(appStmt, 1)
                            let path = self.colText(appStmt, 2)
                            let disp = AppResolver.shared.displayName(for: proc, bundleId: bid, path: path)
                            let cat = AppCategoryCatalog.classify(process: proc, displayName: disp, bundleId: bid, overrides: categoryOverrides)
                            let row = AppUsageRow(
                                process: proc,
                                memberProcesses: [proc],
                                displayName: disp,
                                bundleId: bid,
                                path: path,
                                category: cat,
                                wanUp: self.colU64(appStmt, 3),
                                wanDown: self.colU64(appStmt, 4),
                                lanUp: self.colU64(appStmt, 5),
                                lanDown: self.colU64(appStmt, 6),
                                idleWanUp: self.colU64(appStmt, 7)
                            )
                            rawAppMap[proc] = row
                        }
                    }
                    sqlite3_finalize(appStmt)

                    // 3. 按 (hour_ts, location_id, proxy_process) 逐小时核验父代理预算上限后再汇总客户端归因，防止跨小时超额抵扣
                    let attrSQL = """
                    SELECT p.hour_ts, p.location_id, p.proxy_process, p.app_process, p.bundle_id, p.path,
                           p.est_wan_up, p.est_wan_down, p.est_idle_wan_up,
                           u.wan_up, u.wan_down
                    FROM proxy_attribution_hour p
                    LEFT JOIN usage_hour u
                      ON u.hour_ts = p.hour_ts AND u.location_id = p.location_id AND u.process = p.proxy_process
                    WHERE p.hour_ts IN (\(hourPlaceholders)) AND \(pLocCond.clause);
                    """
                    var attrStmt: OpaquePointer?
                    if sqlite3_prepare_v2(db, attrSQL, -1, &attrStmt, nil) == SQLITE_OK {
                        bindHoursAndLoc(attrStmt, locVal: pLocCond.bindLoc)
                        let clampedRows = self.collectAndClampProxyRowsPerHour(stmt: attrStmt)
                        for r in clampedRows {
                            let key = "\(r.proxyProcess)|\(r.displayName)"
                            if var cur = attrMap[key] {
                                cur.estWanUp &+= r.estWanUp
                                cur.estWanDown &+= r.estWanDown
                                cur.estIdleWanUp &+= r.estIdleWanUp
                                if cur.bundleId.isEmpty && !r.bundleId.isEmpty { cur.bundleId = r.bundleId }
                                if cur.path.isEmpty && !r.path.isEmpty { cur.path = r.path }
                                attrMap[key] = cur
                            } else {
                                attrMap[key] = r
                            }
                        }
                    }
                    sqlite3_finalize(attrStmt)

                    // 4. 一次查询聚合全部匹配整点的 destinations_hour
                    let destSQL = """
                    SELECT dest_key, MAX(service_name), MAX(is_proxied), app_process, MAX(bundle_id),
                           COALESCE(SUM(wan_up),0), COALESCE(SUM(wan_down),0),
                           MIN(first_seen_ts), MAX(last_seen_ts)
                    FROM destinations_hour
                    WHERE hour_ts IN (\(hourPlaceholders)) AND \(locCond.clause)
                    GROUP BY dest_key, app_process;
                    """
                    var destStmt: OpaquePointer?
                    if sqlite3_prepare_v2(db, destSQL, -1, &destStmt, nil) == SQLITE_OK {
                        bindHoursAndLoc(destStmt, locVal: locCond.bindLoc)
                        var dGrouped: [String: (svc: String, proxied: Bool, wu: UInt64, wd: UInt64, fTs: Int, lTs: Int, apps: [String: DestinationAppSlice])] = [:]
                        while sqlite3_step(destStmt) == SQLITE_ROW {
                            let dk = self.colText(destStmt, 0)
                            if Self.isExcludedDestinationKey(dk) { continue }
                            let svc = self.colText(destStmt, 1)
                            let isProx = sqlite3_column_int(destStmt, 2) != 0
                            let aProc = self.colText(destStmt, 3)
                            let bid = self.colText(destStmt, 4)
                            let wu = self.colU64(destStmt, 5)
                            let wd = self.colU64(destStmt, 6)
                            let fTs = Int(sqlite3_column_int64(destStmt, 7))
                            let lTs = Int(sqlite3_column_int64(destStmt, 8))
                            let disp = AppResolver.shared.displayName(for: aProc, bundleId: bid, path: "")
                            var entry = dGrouped[dk] ?? (svc: svc, proxied: isProx, wu: 0, wd: 0, fTs: fTs, lTs: lTs, apps: [:])
                            if entry.svc.isEmpty && !svc.isEmpty { entry.svc = svc }
                            if isProx { entry.proxied = true }
                            entry.wu &+= wu
                            entry.wd &+= wd
                            if fTs > 0 { entry.fTs = entry.fTs == 0 ? fTs : min(entry.fTs, fTs) }
                            entry.lTs = max(entry.lTs, lTs)
                            if var ae = entry.apps[disp] {
                                ae.wanUp &+= wu
                                ae.wanDown &+= wd
                                entry.apps[disp] = ae
                            } else {
                                entry.apps[disp] = DestinationAppSlice(process: aProc, displayName: disp, bundleId: bid, wanUp: wu, wanDown: wd)
                            }
                            dGrouped[dk] = entry
                        }
                        for (dk, v) in dGrouped where v.wu > 0 || v.wd > 0 {
                            destMap[dk] = DestinationSummaryRow(
                                destKey: dk,
                                serviceName: v.svc,
                                isProxiedNode: v.proxied,
                                wanUp: v.wu,
                                wanDown: v.wd,
                                firstSeenTs: v.fTs,
                                lastSeenTs: v.lTs,
                                apps: v.apps.values.sorted { ($0.wanUp &+ $0.wanDown) > ($1.wanUp &+ $1.wanDown) }
                            )
                        }
                    }
                    sqlite3_finalize(destStmt)
                }
            }

            let mergedApps = Self.mergeProxyIntoRealApps(
                rawApps: Array(rawAppMap.values),
                proxyAttrs: Array(attrMap.values),
                overrides: categoryOverrides
            )
            let sortedDests = destMap.values.sorted { ($0.wanUp &+ $0.wanDown) > ($1.wanUp &+ $1.wanDown) }

            let snap = TimeMachineDrilldownSnapshot(
                id: "heat_\(weekday)_\(hour)",
                title: String(format: "%@ %02d:00–%02d:59 流量明细", weekdayName, hour, hour),
                subtitle: "汇总近 4 周共 \(matchedHourWindows.count) 个同时段记录，排查固定时间运行的后台任务",
                bucket: sumBucket,
                topApps: Array(mergedApps.prefix(8)),
                topDestinations: Array(sortedDests.prefix(6))
            )
            DispatchQueue.main.async { completion(snap) }
        }
    }

    private static func mergeProxyIntoRealApps(
        rawApps: [AppUsageRow],
        proxyAttrs: [ProxyAttributionRow],
        overrides: [String: AppCategory]
    ) -> [AppUsageRow] {
        ProxyAttributionEngine.merge(
            rawProcs: rawApps,
            proxyAttrs: proxyAttrs,
            overrides: overrides
        ).allActive
    }

    // MARK: - Raw Query Implementations (Queue Isolated)

    private struct RawHourlyProxyRow {
        let hourTs: Int
        let locId: String
        let proxyProc: String
        let appProc: String
        let bid: String
        let path: String
        let estUp: UInt64
        let estDown: UInt64
        let estIdleUp: UInt64
        let parentCapUp: UInt64?
        let parentCapDown: UInt64?
    }

    private func clampRawHourlyProxyRows(_ rawRows: [RawHourlyProxyRow]) -> [(hourTs: Int, row: ProxyAttributionRow)] {
        guard !rawRows.isEmpty else { return [] }
        struct GroupKey: Hashable {
            let hourTs: Int
            let locId: String
            let proxyProc: String
        }
        var sumByGroup: [GroupKey: (up: UInt64, down: UInt64)] = [:]
        var capByGroup: [GroupKey: (up: UInt64?, down: UInt64?)] = [:]
        var usedByGroup: [GroupKey: (up: UInt64, down: UInt64)] = [:]
        var bundleToCanonical: [String: String] = [:]
        var dispCache: [String: String] = [:]

        for r in rawRows {
            let gk = GroupKey(hourTs: r.hourTs, locId: r.locId, proxyProc: r.proxyProc)
            if r.appProc != "__proxy_direct__" {
                var cur = sumByGroup[gk] ?? (0, 0)
                cur.up &+= r.estUp
                cur.down &+= r.estDown
                sumByGroup[gk] = cur
            }
            capByGroup[gk] = (r.parentCapUp, r.parentCapDown)

            let ck = "\(r.appProc)|\(r.bid)|\(r.path)"
            let disp: String
            if let hit = dispCache[ck] {
                disp = hit
            } else {
                let d = AppResolver.shared.displayName(for: r.appProc, bundleId: r.bid, path: r.path)
                dispCache[ck] = d
                disp = d
            }
            if !r.bid.isEmpty && r.appProc != "__proxy_direct__" && bundleToCanonical[r.bid.lowercased()] == nil {
                bundleToCanonical[r.bid.lowercased()] = disp
            }
        }

        var output: [(hourTs: Int, row: ProxyAttributionRow)] = []
        output.reserveCapacity(rawRows.count)

        for r in rawRows {
            let gk = GroupKey(hourTs: r.hourTs, locId: r.locId, proxyProc: r.proxyProc)
            let caps = capByGroup[gk] ?? (nil, nil)
            let sums = sumByGroup[gk] ?? (0, 0)
            var used = usedByGroup[gk] ?? (0, 0)

            let capUp = caps.up ?? 0
            let effUp: UInt64
            if r.appProc == "__proxy_direct__" {
                effUp = min(r.estUp, capUp)
            } else {
                let rem = capUp > used.up ? (capUp - used.up) : 0
                if capUp == 0 || rem == 0 {
                    effUp = 0
                } else if sums.up > capUp && sums.up > 0 {
                    effUp = min(rem, UInt64((Double(r.estUp) * Double(capUp)) / Double(sums.up)))
                } else {
                    effUp = min(rem, r.estUp)
                }
                used.up &+= effUp
            }

            let capDown = caps.down ?? 0
            let effDown: UInt64
            if r.appProc == "__proxy_direct__" {
                effDown = min(r.estDown, capDown)
            } else {
                let rem = capDown > used.down ? (capDown - used.down) : 0
                if capDown == 0 || rem == 0 {
                    effDown = 0
                } else if sums.down > capDown && sums.down > 0 {
                    effDown = min(rem, UInt64((Double(r.estDown) * Double(capDown)) / Double(sums.down)))
                } else {
                    effDown = min(rem, r.estDown)
                }
                used.down &+= effDown
            }
            usedByGroup[gk] = used

            guard effUp > 0 || effDown > 0 else { continue }
            let effIdle = min(effUp, r.estIdleUp)
            let ck = "\(r.appProc)|\(r.bid)|\(r.path)"
            let baseDisp = dispCache[ck] ?? AppResolver.shared.displayName(for: r.appProc, bundleId: r.bid, path: r.path)
            let canonicalDisp = (!r.bid.isEmpty && r.appProc != "__proxy_direct__" ? bundleToCanonical[r.bid.lowercased()] : nil) ?? baseDisp

            output.append((
                r.hourTs,
                ProxyAttributionRow(
                    proxyProcess: r.proxyProc,
                    appProcess: r.appProc,
                    displayName: canonicalDisp,
                    bundleId: r.bid,
                    path: r.path,
                    estWanUp: effUp,
                    estWanDown: effDown,
                    estIdleWanUp: effIdle
                )
            ))
        }
        return output
    }

    private func collectAndClampProxyRowsPerHour(stmt: OpaquePointer?) -> [ProxyAttributionRow] {
        var rawRows: [RawHourlyProxyRow] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let capUp: UInt64? = sqlite3_column_type(stmt, 9) == SQLITE_NULL ? nil : colU64(stmt, 9)
            let capDown: UInt64? = sqlite3_column_type(stmt, 10) == SQLITE_NULL ? nil : colU64(stmt, 10)
            rawRows.append(RawHourlyProxyRow(
                hourTs: Int(sqlite3_column_int64(stmt, 0)),
                locId: colText(stmt, 1),
                proxyProc: colText(stmt, 2),
                appProc: colText(stmt, 3),
                bid: colText(stmt, 4),
                path: colText(stmt, 5),
                estUp: colU64(stmt, 6),
                estDown: colU64(stmt, 7),
                estIdleUp: colU64(stmt, 8),
                parentCapUp: capUp,
                parentCapDown: capDown
            ))
        }
        return clampRawHourlyProxyRows(rawRows).map(\.row)
    }

    func queryMinuteSeriesRaw(from startTs: Int, to endTs: Int, locationFilter: LocationFilterSelection) -> [Int: TrafficBucket] {
        withReadConnection([:]) { db in
            let locCond = locationSQLClause(for: locationFilter)
            let sql = """
            SELECT ts, COALESCE(SUM(wan_up),0), COALESCE(SUM(wan_down),0),
                   COALESCE(SUM(lan_up),0), COALESCE(SUM(lan_down),0),
                   COALESCE(SUM(total_up),0), COALESCE(SUM(total_down),0),
                   COALESCE(SUM(idle_wan_up),0), COALESCE(SUM(idle_wan_down),0)
            FROM samples_minute
            WHERE ts >= ?1 AND ts < ?2 AND \(locCond.clause)
            GROUP BY ts
            ORDER BY ts ASC;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [:] }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, Int64(startTs))
            sqlite3_bind_int64(stmt, 2, Int64(endTs))
            if let loc = locCond.bindLoc { bindText(stmt, 3, loc) }
            var out: [Int: TrafficBucket] = [:]
            while sqlite3_step(stmt) == SQLITE_ROW {
                let m = Int(sqlite3_column_int64(stmt, 0))
                out[m] = TrafficBucket(
                    wanUp: colU64(stmt, 1),
                    wanDown: colU64(stmt, 2),
                    lanUp: colU64(stmt, 3),
                    lanDown: colU64(stmt, 4),
                    totalUp: colU64(stmt, 5),
                    totalDown: colU64(stmt, 6),
                    idleWanUp: colU64(stmt, 7),
                    idleWanDown: colU64(stmt, 8)
                )
            }
            return out
        }
    }

    func queryMinutesTotalsRaw(from startTs: Int, to endTs: Int, locationFilter: LocationFilterSelection) -> TrafficBucket {
        withReadConnection(TrafficBucket()) { db in
            let locCond = locationSQLClause(for: locationFilter)
            let sql = """
            SELECT COALESCE(SUM(wan_up),0), COALESCE(SUM(wan_down),0),
                   COALESCE(SUM(lan_up),0), COALESCE(SUM(lan_down),0),
                   COALESCE(SUM(total_up),0), COALESCE(SUM(total_down),0),
                   COALESCE(SUM(idle_wan_up),0), COALESCE(SUM(idle_wan_down),0)
            FROM samples_minute
            WHERE ts >= ?1 AND ts < ?2 AND \(locCond.clause);
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return TrafficBucket() }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, Int64(startTs))
            sqlite3_bind_int64(stmt, 2, Int64(endTs))
            if let loc = locCond.bindLoc { bindText(stmt, 3, loc) }
            if sqlite3_step(stmt) == SQLITE_ROW {
                return TrafficBucket(
                    wanUp: colU64(stmt, 0),
                    wanDown: colU64(stmt, 1),
                    lanUp: colU64(stmt, 2),
                    lanDown: colU64(stmt, 3),
                    totalUp: colU64(stmt, 4),
                    totalDown: colU64(stmt, 5),
                    idleWanUp: colU64(stmt, 6),
                    idleWanDown: colU64(stmt, 7)
                )
            }
            return TrafficBucket()
        }
    }

    func queryTotalsRaw(from startTs: Int, to endTs: Int, locationFilter: LocationFilterSelection) -> TrafficBucket {
        withReadConnection(TrafficBucket()) { db in
            let locCond = locationSQLClause(for: locationFilter)
            let sql = """
            SELECT COALESCE(SUM(wan_up),0), COALESCE(SUM(wan_down),0),
                   COALESCE(SUM(lan_up),0), COALESCE(SUM(lan_down),0),
                   COALESCE(SUM(total_up),0), COALESCE(SUM(total_down),0),
                   COALESCE(SUM(idle_wan_up),0), COALESCE(SUM(idle_wan_down),0)
            FROM totals_hour
            WHERE hour_ts >= ?1 AND hour_ts < ?2 AND \(locCond.clause);
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return TrafficBucket() }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, Int64(startTs))
            sqlite3_bind_int64(stmt, 2, Int64(endTs))
            if let loc = locCond.bindLoc { bindText(stmt, 3, loc) }
            if sqlite3_step(stmt) == SQLITE_ROW {
                return TrafficBucket(
                    wanUp: colU64(stmt, 0),
                    wanDown: colU64(stmt, 1),
                    lanUp: colU64(stmt, 2),
                    lanDown: colU64(stmt, 3),
                    totalUp: colU64(stmt, 4),
                    totalDown: colU64(stmt, 5),
                    idleWanUp: colU64(stmt, 6),
                    idleWanDown: colU64(stmt, 7)
                )
            }
            return TrafficBucket()
        }
    }

    func queryHourlyTotalsRaw(from startTs: Int, to endTs: Int, locationFilter: LocationFilterSelection) -> [Int: TrafficBucket] {
        withReadConnection([:]) { db in
            let locCond = locationSQLClause(for: locationFilter)
            let sql = """
            SELECT hour_ts, COALESCE(SUM(wan_up),0), COALESCE(SUM(wan_down),0),
                   COALESCE(SUM(lan_up),0), COALESCE(SUM(lan_down),0),
                   COALESCE(SUM(total_up),0), COALESCE(SUM(total_down),0),
                   COALESCE(SUM(idle_wan_up),0), COALESCE(SUM(idle_wan_down),0)
            FROM totals_hour
            WHERE hour_ts >= ?1 AND hour_ts < ?2 AND \(locCond.clause)
            GROUP BY hour_ts
            ORDER BY hour_ts ASC;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [:] }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, Int64(startTs))
            sqlite3_bind_int64(stmt, 2, Int64(endTs))
            if let loc = locCond.bindLoc { bindText(stmt, 3, loc) }
            var out: [Int: TrafficBucket] = [:]
            while sqlite3_step(stmt) == SQLITE_ROW {
                let h = Int(sqlite3_column_int64(stmt, 0))
                out[h] = TrafficBucket(
                    wanUp: colU64(stmt, 1),
                    wanDown: colU64(stmt, 2),
                    lanUp: colU64(stmt, 3),
                    lanDown: colU64(stmt, 4),
                    totalUp: colU64(stmt, 5),
                    totalDown: colU64(stmt, 6),
                    idleWanUp: colU64(stmt, 7),
                    idleWanDown: colU64(stmt, 8)
                )
            }
            return out
        }
    }

    /// B4 通用归并规则：先按非空 bundleId 归并，再按友好应用名 displayName 归并；同时提取最近 8 个时段迷你趋势
    func queryAppUsageRaw(
        from startTs: Int,
        to endTs: Int,
        locationFilter: LocationFilterSelection,
        categoryOverrides: [String: AppCategory]
    ) -> [AppUsageRow] {
        withReadConnection([]) { db in
            let locCond = locationSQLClause(for: locationFilter)
            let sql = """
            SELECT hour_ts, process, bundle_id, path, wan_up, wan_down, lan_up, lan_down, idle_wan_up
            FROM usage_hour
            WHERE hour_ts >= ?1 AND hour_ts < ?2 AND \(locCond.clause)
            ORDER BY hour_ts ASC;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, Int64(startTs))
            sqlite3_bind_int64(stmt, 2, Int64(endTs))
            if let loc = locCond.bindLoc { bindText(stmt, 3, loc) }

            struct RawEntry {
                let hourTs: Int
                let proc: String
                let bid: String
                let path: String
                let disp: String
                let wu: UInt64
                let wd: UInt64
                let lu: UInt64
                let ld: UInt64
                let iu: UInt64
            }
            var entries: [RawEntry] = []
            var bundleToCanonicalName: [String: String] = [:]
            var displayCache: [String: String] = [:]

            while sqlite3_step(stmt) == SQLITE_ROW {
                let hTs = Int(sqlite3_column_int64(stmt, 0))
                let proc = colText(stmt, 1)
                let bid = colText(stmt, 2)
                let path = colText(stmt, 3)
                let cacheKey = "\(proc)|\(bid)|\(path)"
                let disp: String
                if let hit = displayCache[cacheKey] {
                    disp = hit
                } else {
                    let resolved = AppResolver.shared.displayName(for: proc, bundleId: bid, path: path)
                    displayCache[cacheKey] = resolved
                    disp = resolved
                }
                if !bid.isEmpty && !ProxyDetector.isProxyCore(proc) && bundleToCanonicalName[bid.lowercased()] == nil {
                    bundleToCanonicalName[bid.lowercased()] = disp
                }
                entries.append(RawEntry(
                    hourTs: hTs,
                    proc: proc,
                    bid: bid,
                    path: path,
                    disp: disp,
                    wu: colU64(stmt, 4),
                    wd: colU64(stmt, 5),
                    lu: colU64(stmt, 6),
                    ld: colU64(stmt, 7),
                    iu: colU64(stmt, 8)
                ))
            }

            // 构建迷你趋势桶（分成 8 段）
            let span = max(3600, endTs - startTs)
            let bucketWidth = max(3600, span / 8)

            var grouped: [String: AppUsageRow] = [:]
            for e in entries {
                let canonicalDisp: String
                if ProxyDetector.isProxyCore(e.proc) {
                    canonicalDisp = e.disp
                } else if !e.bid.isEmpty, let bDisp = bundleToCanonicalName[e.bid.lowercased()] {
                    canonicalDisp = bDisp
                } else {
                    canonicalDisp = e.disp
                }
                let groupKey = ProxyDetector.isProxyCore(e.proc) ? "proxy::\(e.proc)" : "app::\(canonicalDisp)"
                let slotIdx = min(7, max(0, (e.hourTs - startTs) / bucketWidth))

                if var cur = grouped[groupKey] {
                    cur.wanUp &+= e.wu
                    cur.wanDown &+= e.wd
                    cur.lanUp &+= e.lu
                    cur.lanDown &+= e.ld
                    cur.idleWanUp &+= e.iu
                    if !cur.memberProcesses.contains(e.proc) {
                        cur.memberProcesses.append(e.proc)
                    }
                    if cur.bundleId.isEmpty && !e.bid.isEmpty { cur.bundleId = e.bid }
                    if cur.path.isEmpty && !e.path.isEmpty { cur.path = e.path }
                    cur.trendSparkline[slotIdx] += Double(e.wu > 0 ? e.wu : (e.lu &+ e.wd))
                    cur.category = AppCategoryCatalog.classify(process: cur.process, displayName: cur.displayName, bundleId: cur.bundleId, overrides: categoryOverrides)
                    grouped[groupKey] = cur
                } else {
                    var spark = Array(repeating: 0.0, count: 8)
                    spark[slotIdx] = Double(e.wu > 0 ? e.wu : (e.lu &+ e.wd))
                    let cat = AppCategoryCatalog.classify(process: e.proc, displayName: canonicalDisp, bundleId: e.bid, overrides: categoryOverrides)
                    grouped[groupKey] = AppUsageRow(
                        process: e.proc,
                        memberProcesses: [e.proc],
                        displayName: canonicalDisp,
                        bundleId: e.bid,
                        path: e.path,
                        category: cat,
                        wanUp: e.wu,
                        wanDown: e.wd,
                        lanUp: e.lu,
                        lanDown: e.ld,
                        idleWanUp: e.iu,
                        trendSparkline: spark
                    )
                }
            }
            return grouped.values.sorted { $0.wanUp > $1.wanUp }
        }
    }

    func queryProxyAttributionRaw(from startTs: Int, to endTs: Int, locationFilter: LocationFilterSelection) -> [ProxyAttributionRow] {
        withReadConnection([]) { db in
            let locCond = locationSQLClause(for: locationFilter, columnName: "p.location_id")
            let sql = """
            SELECT p.hour_ts, p.location_id, p.proxy_process, p.app_process, p.bundle_id, p.path,
                   p.est_wan_up, p.est_wan_down, p.est_idle_wan_up,
                   u.wan_up, u.wan_down
            FROM proxy_attribution_hour p
            LEFT JOIN usage_hour u
              ON u.hour_ts = p.hour_ts AND u.location_id = p.location_id AND u.process = p.proxy_process
            WHERE p.hour_ts >= ?1 AND p.hour_ts < ?2 AND \(locCond.clause)
            ORDER BY p.hour_ts ASC;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, Int64(startTs))
            sqlite3_bind_int64(stmt, 2, Int64(endTs))
            if let loc = locCond.bindLoc { bindText(stmt, 3, loc) }

            var rawRows: [RawHourlyProxyRow] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                let capUp: UInt64? = sqlite3_column_type(stmt, 9) == SQLITE_NULL ? nil : colU64(stmt, 9)
                let capDown: UInt64? = sqlite3_column_type(stmt, 10) == SQLITE_NULL ? nil : colU64(stmt, 10)
                rawRows.append(RawHourlyProxyRow(
                    hourTs: Int(sqlite3_column_int64(stmt, 0)),
                    locId: colText(stmt, 1),
                    proxyProc: colText(stmt, 2),
                    appProc: colText(stmt, 3),
                    bid: colText(stmt, 4),
                    path: colText(stmt, 5),
                    estUp: colU64(stmt, 6),
                    estDown: colU64(stmt, 7),
                    estIdleUp: colU64(stmt, 8),
                    parentCapUp: capUp,
                    parentCapDown: capDown
                ))
            }

            let span = max(3600, endTs - startTs)
            let bucketWidth = max(3600, span / 8)
            let clampedWithHour = clampRawHourlyProxyRows(rawRows)
            var grouped: [String: ProxyAttributionRow] = [:]
            for (hTs, item) in clampedWithHour {
                let slotIdx = min(7, max(0, (hTs - startTs) / bucketWidth))
                let signal = Double(item.estWanUp > 0 ? item.estWanUp : item.estWanDown)
                let key = "\(item.proxyProcess)|\(item.displayName)"
                if var existing = grouped[key] {
                    existing.estWanUp &+= item.estWanUp
                    existing.estWanDown &+= item.estWanDown
                    existing.estIdleWanUp &+= item.estIdleWanUp
                    if existing.bundleId.isEmpty && !item.bundleId.isEmpty { existing.bundleId = item.bundleId }
                    if existing.path.isEmpty && !item.path.isEmpty { existing.path = item.path }
                    if existing.trendSparkline.count < 8 {
                        existing.trendSparkline = Array(repeating: 0.0, count: 8)
                    }
                    existing.trendSparkline[slotIdx] += signal
                    grouped[key] = existing
                } else {
                    var copy = item
                    var spark = Array(repeating: 0.0, count: 8)
                    spark[slotIdx] = signal
                    copy.trendSparkline = spark
                    grouped[key] = copy
                }
            }
            return grouped.values.sorted { $0.estWanUp > $1.estWanUp }
        }
    }

    func querySingleAppHourlyRaw(
        processes: [String],
        from startTs: Int,
        to endTs: Int,
        locationFilter: LocationFilterSelection,
        includeProxyAttribution: Bool = true,
        parentProxy: String? = nil
    ) -> [Int: TrafficBucket] {
        let uniqueProcs = Array(Set(processes)).filter { !$0.isEmpty }
        guard !uniqueProcs.isEmpty else { return [:] }
        let targetSet = Set(uniqueProcs)

        return withReadConnection([:]) { db in
            var out: [Int: TrafficBucket] = [:]

            // 若指定了 parentProxy（代理展开子行），仅统计经该父代理转发的客户端分时估算流量，并严格按每小时每位置父代理物理上限钳制
            if let parent = parentProxy, !parent.isEmpty {
                guard includeProxyAttribution else { return [:] }
                let locCond = locationSQLClause(for: locationFilter, paramIndex: 4, columnName: "p.location_id")
                let sql = """
                SELECT p.hour_ts, p.location_id, p.proxy_process, p.app_process, p.bundle_id, p.path,
                       p.est_wan_up, p.est_wan_down, p.est_idle_wan_up,
                       u.wan_up, u.wan_down
                FROM proxy_attribution_hour p
                LEFT JOIN usage_hour u
                  ON u.hour_ts = p.hour_ts AND u.location_id = p.location_id AND u.process = p.proxy_process
                WHERE p.hour_ts >= ?1 AND p.hour_ts < ?2 AND p.proxy_process = ?3 AND \(locCond.clause)
                ORDER BY p.hour_ts ASC;
                """
                var stmt: OpaquePointer?
                if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                    sqlite3_bind_int64(stmt, 1, Int64(startTs))
                    sqlite3_bind_int64(stmt, 2, Int64(endTs))
                    bindText(stmt, 3, parent)
                    if let loc = locCond.bindLoc {
                        bindText(stmt, 4, loc)
                    }
                    var rawRows: [RawHourlyProxyRow] = []
                    while sqlite3_step(stmt) == SQLITE_ROW {
                        let capUp: UInt64? = sqlite3_column_type(stmt, 9) == SQLITE_NULL ? nil : colU64(stmt, 9)
                        let capDown: UInt64? = sqlite3_column_type(stmt, 10) == SQLITE_NULL ? nil : colU64(stmt, 10)
                        rawRows.append(RawHourlyProxyRow(
                            hourTs: Int(sqlite3_column_int64(stmt, 0)),
                            locId: colText(stmt, 1),
                            proxyProc: colText(stmt, 2),
                            appProc: colText(stmt, 3),
                            bid: colText(stmt, 4),
                            path: colText(stmt, 5),
                            estUp: colU64(stmt, 6),
                            estDown: colU64(stmt, 7),
                            estIdleUp: colU64(stmt, 8),
                            parentCapUp: capUp,
                            parentCapDown: capDown
                        ))
                    }
                    for (h, r) in clampRawHourlyProxyRows(rawRows) where targetSet.contains(r.appProcess) {
                        var cur = out[h] ?? TrafficBucket()
                        cur.wanUp &+= r.estWanUp
                        cur.wanDown &+= r.estWanDown
                        cur.totalUp &+= r.estWanUp
                        cur.totalDown &+= r.estWanDown
                        cur.idleWanUp &+= r.estIdleWanUp
                        out[h] = cur
                    }
                }
                sqlite3_finalize(stmt)
                return out
            }

            // 1. 直连物理套接字分时流量
            let procPlaceholders = uniqueProcs.enumerated()
                .map { "?\($0.offset + 3)" }
                .joined(separator: ",")
            let locBindIdx = Int32(uniqueProcs.count + 3)
            let locCond = locationSQLClause(for: locationFilter, paramIndex: locBindIdx)

            let sql = """
            SELECT hour_ts, COALESCE(SUM(wan_up),0), COALESCE(SUM(wan_down),0), COALESCE(SUM(lan_up),0), COALESCE(SUM(lan_down),0), COALESCE(SUM(idle_wan_up),0)
            FROM usage_hour
            WHERE process IN (\(procPlaceholders)) AND hour_ts >= ?1 AND hour_ts < ?2 AND \(locCond.clause)
            GROUP BY hour_ts
            ORDER BY hour_ts ASC;
            """
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                sqlite3_bind_int64(stmt, 1, Int64(startTs))
                sqlite3_bind_int64(stmt, 2, Int64(endTs))
                for (idx, proc) in uniqueProcs.enumerated() {
                    bindText(stmt, Int32(idx + 3), proc)
                }
                if let loc = locCond.bindLoc {
                    bindText(stmt, locBindIdx, loc)
                }
                while sqlite3_step(stmt) == SQLITE_ROW {
                    let h = Int(sqlite3_column_int64(stmt, 0))
                    let wu = colU64(stmt, 1)
                    let wd = colU64(stmt, 2)
                    let lu = colU64(stmt, 3)
                    let ld = colU64(stmt, 4)
                    let iu = colU64(stmt, 5)
                    out[h] = TrafficBucket(
                        wanUp: wu,
                        wanDown: wd,
                        lanUp: lu,
                        lanDown: ld,
                        totalUp: wu &+ lu,
                        totalDown: wd &+ ld,
                        idleWanUp: iu
                    )
                }
            }
            sqlite3_finalize(stmt)

            // 2. 合入经代理转发的分时公网估算（按每小时每位置核验父代理物理上限）
            let nonProxyProcs = uniqueProcs.filter {
                !ProxyDetector.isProxyCore($0) && $0 != "__proxy_direct__" && $0 != "__unattributed_history__"
            }
            if includeProxyAttribution && !nonProxyProcs.isEmpty {
                let targetNonProxySet = Set(nonProxyProcs)
                let pLocCond = locationSQLClause(for: locationFilter, paramIndex: 3, columnName: "p.location_id")
                let attrSQL = """
                SELECT p.hour_ts, p.location_id, p.proxy_process, p.app_process, p.bundle_id, p.path,
                       p.est_wan_up, p.est_wan_down, p.est_idle_wan_up,
                       u.wan_up, u.wan_down
                FROM proxy_attribution_hour p
                LEFT JOIN usage_hour u
                  ON u.hour_ts = p.hour_ts AND u.location_id = p.location_id AND u.process = p.proxy_process
                WHERE p.hour_ts >= ?1 AND p.hour_ts < ?2 AND \(pLocCond.clause)
                ORDER BY p.hour_ts ASC;
                """
                var attrStmt: OpaquePointer?
                if sqlite3_prepare_v2(db, attrSQL, -1, &attrStmt, nil) == SQLITE_OK {
                    sqlite3_bind_int64(attrStmt, 1, Int64(startTs))
                    sqlite3_bind_int64(attrStmt, 2, Int64(endTs))
                    if let loc = pLocCond.bindLoc {
                        bindText(attrStmt, 3, loc)
                    }
                    var rawRows: [RawHourlyProxyRow] = []
                    while sqlite3_step(attrStmt) == SQLITE_ROW {
                        let capUp: UInt64? = sqlite3_column_type(attrStmt, 9) == SQLITE_NULL ? nil : colU64(attrStmt, 9)
                        let capDown: UInt64? = sqlite3_column_type(attrStmt, 10) == SQLITE_NULL ? nil : colU64(attrStmt, 10)
                        rawRows.append(RawHourlyProxyRow(
                            hourTs: Int(sqlite3_column_int64(attrStmt, 0)),
                            locId: colText(attrStmt, 1),
                            proxyProc: colText(attrStmt, 2),
                            appProc: colText(attrStmt, 3),
                            bid: colText(attrStmt, 4),
                            path: colText(attrStmt, 5),
                            estUp: colU64(attrStmt, 6),
                            estDown: colU64(attrStmt, 7),
                            estIdleUp: colU64(attrStmt, 8),
                            parentCapUp: capUp,
                            parentCapDown: capDown
                        ))
                    }
                    for (h, r) in clampRawHourlyProxyRows(rawRows) where targetNonProxySet.contains(r.appProcess) {
                        var cur = out[h] ?? TrafficBucket()
                        cur.wanUp &+= r.estWanUp
                        cur.wanDown &+= r.estWanDown
                        cur.totalUp &+= r.estWanUp
                        cur.totalDown &+= r.estWanDown
                        cur.idleWanUp &+= r.estIdleWanUp
                        out[h] = cur
                    }
                }
                sqlite3_finalize(attrStmt)
            }

            return out
        }
    }

    func queryUploadEventsRaw(from startTs: Int, to endTs: Int, locationFilter: LocationFilterSelection) -> [UploadEventRecord] {
        withReadConnection([]) { db in
            let locCond = locationSQLClause(for: locationFilter)
            let sql = """
            SELECT id, location_id, start_ts, end_ts, total_wan_up, peak_rate_bps, was_idle,
                   top_apps_json, top_dests_json, series_json
            FROM upload_events
            WHERE start_ts >= ?1 AND start_ts < ?2 AND \(locCond.clause)
            ORDER BY start_ts DESC;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, Int64(startTs))
            sqlite3_bind_int64(stmt, 2, Int64(endTs))
            if let loc = locCond.bindLoc { bindText(stmt, 3, loc) }

            let dec = JSONDecoder()
            var list: [UploadEventRecord] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                let rowId = sqlite3_column_int64(stmt, 0)
                let locId = colText(stmt, 1)
                let sTs = Int(sqlite3_column_int64(stmt, 2))
                let eTs = Int(sqlite3_column_int64(stmt, 3))
                let tot = colU64(stmt, 4)
                let peak = sqlite3_column_double(stmt, 5)
                let idle = sqlite3_column_int(stmt, 6) != 0
                let appsStr = colText(stmt, 7)
                let destsStr = colText(stmt, 8)
                let serStr = colText(stmt, 9)

                let apps = (try? dec.decode([UploadEventAppSlice].self, from: Data(appsStr.utf8))) ?? []
                let dests = (try? dec.decode([UploadEventDestSlice].self, from: Data(destsStr.utf8))) ?? []
                let series = (try? dec.decode([Double].self, from: Data(serStr.utf8))) ?? []

                list.append(UploadEventRecord(
                    id: rowId,
                    locationId: locId,
                    startTs: sTs,
                    endTs: eTs,
                    totalWanUp: tot,
                    peakRateBps: peak,
                    wasIdle: idle,
                    topApps: apps,
                    topDestinations: dests,
                    rateSeries: series
                ))
            }
            return list
        }
    }

    func queryUploadEventsCountRaw(from startTs: Int, to endTs: Int, locationFilter: LocationFilterSelection) -> Int {
        withReadConnection(0) { db in
            let locCond = locationSQLClause(for: locationFilter)
            let sql = "SELECT COUNT(*) FROM upload_events WHERE start_ts >= ?1 AND start_ts < ?2 AND \(locCond.clause);"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return 0 }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, Int64(startTs))
            sqlite3_bind_int64(stmt, 2, Int64(endTs))
            if let loc = locCond.bindLoc { bindText(stmt, 3, loc) }
            if sqlite3_step(stmt) == SQLITE_ROW {
                return Int(sqlite3_column_int64(stmt, 0))
            }
            return 0
        }
    }

    func queryDestinationsCountRaw(from startTs: Int, to endTs: Int, locationFilter: LocationFilterSelection) -> Int {
        withReadConnection(0) { db in
            let locCond = locationSQLClause(for: locationFilter)
            let sql = """
            SELECT dest_key FROM destinations_hour
            WHERE hour_ts >= ?1 AND hour_ts < ?2 AND (wan_up > 0 OR wan_down > 0) AND \(locCond.clause)
            GROUP BY dest_key;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return 0 }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, Int64(startTs))
            sqlite3_bind_int64(stmt, 2, Int64(endTs))
            if let loc = locCond.bindLoc { bindText(stmt, 3, loc) }
            var count = 0
            while sqlite3_step(stmt) == SQLITE_ROW {
                let dk = colText(stmt, 0)
                if !Self.isExcludedDestinationKey(dk) {
                    count += 1
                }
            }
            return count
        }
    }

    func queryDestinationsRaw(from startTs: Int, to endTs: Int, locationFilter: LocationFilterSelection) -> [DestinationSummaryRow] {
        withReadConnection([]) { db in
            let locCond = locationSQLClause(for: locationFilter)
            let sql = """
            SELECT dest_key, MAX(service_name), MAX(is_proxied), app_process, MAX(bundle_id),
                   COALESCE(SUM(wan_up),0), COALESCE(SUM(wan_down),0),
                   MIN(first_seen_ts), MAX(last_seen_ts)
            FROM destinations_hour
            WHERE hour_ts >= ?1 AND hour_ts < ?2 AND \(locCond.clause)
            GROUP BY dest_key, app_process;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, Int64(startTs))
            sqlite3_bind_int64(stmt, 2, Int64(endTs))
            if let loc = locCond.bindLoc { bindText(stmt, 3, loc) }

            var map: [String: (svc: String, proxied: Bool, wu: UInt64, wd: UInt64, firstTs: Int, lastTs: Int, apps: [String: DestinationAppSlice])] = [:]
            while sqlite3_step(stmt) == SQLITE_ROW {
                let rawDestKey = colText(stmt, 0)
                let destKey = DestinationAnalyzer.cleanDisplayKey(rawDestKey)
                if Self.isExcludedDestinationKey(destKey) {
                    continue
                }
                let svc = colText(stmt, 1)
                let isProxied = (sqlite3_column_int(stmt, 2) != 0) || rawDestKey.hasSuffix("(代理节点)")
                let appProc = colText(stmt, 3)
                let bid = colText(stmt, 4)
                let wu = colU64(stmt, 5)
                let wd = colU64(stmt, 6)
                let fTs = Int(sqlite3_column_int64(stmt, 7))
                let lTs = Int(sqlite3_column_int64(stmt, 8))
                let disp = AppResolver.shared.displayName(for: appProc, bundleId: bid, path: "")

                var entry = map[destKey] ?? (svc: svc, proxied: isProxied, wu: 0, wd: 0, firstTs: fTs, lastTs: lTs, apps: [:])
                if entry.svc.isEmpty && !svc.isEmpty { entry.svc = svc }
                if isProxied { entry.proxied = true }
                entry.wu &+= wu
                entry.wd &+= wd
                if fTs > 0 { entry.firstTs = entry.firstTs == 0 ? fTs : min(entry.firstTs, fTs) }
                entry.lastTs = max(entry.lastTs, lTs)

                if var appEntry = entry.apps[disp] {
                    appEntry.wanUp &+= wu
                    appEntry.wanDown &+= wd
                    entry.apps[disp] = appEntry
                } else {
                    entry.apps[disp] = DestinationAppSlice(
                        process: appProc,
                        displayName: disp,
                        bundleId: bid,
                        wanUp: wu,
                        wanDown: wd
                    )
                }
                map[destKey] = entry
            }

            return map.map { destKey, v in
                DestinationSummaryRow(
                    destKey: destKey,
                    serviceName: v.svc,
                    isProxiedNode: v.proxied,
                    wanUp: v.wu,
                    wanDown: v.wd,
                    firstSeenTs: v.firstTs,
                    lastSeenTs: v.lastTs,
                    apps: v.apps.values.sorted { ($0.wanUp &+ $0.wanDown) > ($1.wanUp &+ $1.wanDown) }
                )
            }
            .filter { $0.wanUp > 0 || $0.wanDown > 0 }
            .sorted { $0.wanUp != $1.wanUp ? ($0.wanUp > $1.wanUp) : ($0.wanDown > $1.wanDown) }
        }
    }

    func queryAllTotalsHoursForExport(locationFilter: LocationFilterSelection = .allLocations) -> [(hourTs: Int, bucket: TrafficBucket)] {
        withReadConnection([]) { db in
            let locCond = locationSQLClause(for: locationFilter)
            let sql = """
            SELECT hour_ts, COALESCE(SUM(wan_up),0), COALESCE(SUM(wan_down),0),
                   COALESCE(SUM(lan_up),0), COALESCE(SUM(lan_down),0),
                   COALESCE(SUM(total_up),0), COALESCE(SUM(total_down),0),
                   COALESCE(SUM(idle_wan_up),0), COALESCE(SUM(idle_wan_down),0)
            FROM totals_hour
            WHERE hour_ts >= ?1 AND hour_ts < ?2 AND \(locCond.clause)
            GROUP BY hour_ts
            ORDER BY hour_ts ASC;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, 0)
            sqlite3_bind_int64(stmt, 2, Int64.max / 2)
            if let loc = locCond.bindLoc { bindText(stmt, 3, loc) }
            var list: [(Int, TrafficBucket)] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                list.append((
                    Int(sqlite3_column_int64(stmt, 0)),
                    TrafficBucket(
                        wanUp: colU64(stmt, 1),
                        wanDown: colU64(stmt, 2),
                        lanUp: colU64(stmt, 3),
                        lanDown: colU64(stmt, 4),
                        totalUp: colU64(stmt, 5),
                        totalDown: colU64(stmt, 6),
                        idleWanUp: colU64(stmt, 7),
                        idleWanDown: colU64(stmt, 8)
                    )
                ))
            }
            return list
        }
    }

    func queryAllTotalsByLocationAndHourForExport(
        locationFilter: LocationFilterSelection = .allLocations
    ) -> [(locationId: String, hourTs: Int, bucket: TrafficBucket)] {
        withReadConnection([]) { db in
            let filter = locationSQLClause(for: locationFilter, paramIndex: 1)
            let sql = """
            SELECT location_id, hour_ts, wan_up, wan_down, lan_up, lan_down, total_up, total_down, idle_wan_up, idle_wan_down
            FROM totals_hour WHERE \(filter.clause)
            ORDER BY location_id ASC, hour_ts ASC;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
            defer { sqlite3_finalize(stmt) }
            if let loc = filter.bindLoc { bindText(stmt, 1, loc) }
            var list: [(String, Int, TrafficBucket)] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                list.append((
                    colText(stmt, 0),
                    Int(sqlite3_column_int64(stmt, 1)),
                    TrafficBucket(
                        wanUp: colU64(stmt, 2),
                        wanDown: colU64(stmt, 3),
                        lanUp: colU64(stmt, 4),
                        lanDown: colU64(stmt, 5),
                        totalUp: colU64(stmt, 6),
                        totalDown: colU64(stmt, 7),
                        idleWanUp: colU64(stmt, 8),
                        idleWanDown: colU64(stmt, 9)
                    )
                ))
            }
            return list
        }
    }

    func queryAllUsageHoursForExport(locationFilter: LocationFilterSelection = .allLocations) -> [(hourTs: Int, row: AppUsageRow)] {
        withReadConnection([]) { db in
            let locCond = locationSQLClause(for: locationFilter)
            let sql = """
            SELECT hour_ts, process, MAX(bundle_id), MAX(path),
                   COALESCE(SUM(wan_up),0), COALESCE(SUM(wan_down),0),
                   COALESCE(SUM(lan_up),0), COALESCE(SUM(lan_down),0),
                   COALESCE(SUM(idle_wan_up),0)
            FROM usage_hour
            WHERE hour_ts >= ?1 AND hour_ts < ?2 AND \(locCond.clause)
            GROUP BY hour_ts, process
            ORDER BY hour_ts ASC, SUM(wan_up) DESC;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, 0)
            sqlite3_bind_int64(stmt, 2, Int64.max / 2)
            if let loc = locCond.bindLoc { bindText(stmt, 3, loc) }
            var list: [(Int, AppUsageRow)] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                let h = Int(sqlite3_column_int64(stmt, 0))
                let proc = colText(stmt, 1)
                let bid = colText(stmt, 2)
                let path = colText(stmt, 3)
                let disp = AppResolver.shared.displayName(for: proc, bundleId: bid, path: path)
                list.append((
                    h,
                    AppUsageRow(
                        process: proc,
                        displayName: disp,
                        bundleId: bid,
                        path: path,
                        wanUp: colU64(stmt, 4),
                        wanDown: colU64(stmt, 5),
                        lanUp: colU64(stmt, 6),
                        lanDown: colU64(stmt, 7),
                        idleWanUp: colU64(stmt, 8)
                    )
                ))
            }
            return list
        }
    }

    func queryAllProxyAttributionHoursForExport(locationFilter: LocationFilterSelection = .allLocations) -> [(hourTs: Int, row: ProxyAttributionRow)] {
        withReadConnection([]) { db in
            let locCond = locationSQLClause(for: locationFilter, columnName: "p.location_id")
            let sql = """
            SELECT p.hour_ts, p.location_id, p.proxy_process, p.app_process, p.bundle_id, p.path,
                   p.est_wan_up, p.est_wan_down, p.est_idle_wan_up,
                   u.wan_up, u.wan_down
            FROM proxy_attribution_hour p
            LEFT JOIN usage_hour u
              ON u.hour_ts = p.hour_ts AND u.location_id = p.location_id AND u.process = p.proxy_process
            WHERE p.hour_ts >= ?1 AND p.hour_ts < ?2 AND \(locCond.clause)
            ORDER BY p.hour_ts ASC;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, 0)
            sqlite3_bind_int64(stmt, 2, Int64.max / 2)
            if let loc = locCond.bindLoc { bindText(stmt, 3, loc) }
            var rawRows: [RawHourlyProxyRow] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                let capUp: UInt64? = sqlite3_column_type(stmt, 9) == SQLITE_NULL ? nil : colU64(stmt, 9)
                let capDown: UInt64? = sqlite3_column_type(stmt, 10) == SQLITE_NULL ? nil : colU64(stmt, 10)
                rawRows.append(RawHourlyProxyRow(
                    hourTs: Int(sqlite3_column_int64(stmt, 0)),
                    locId: colText(stmt, 1),
                    proxyProc: colText(stmt, 2),
                    appProc: colText(stmt, 3),
                    bid: colText(stmt, 4),
                    path: colText(stmt, 5),
                    estUp: colU64(stmt, 6),
                    estDown: colU64(stmt, 7),
                    estIdleUp: colU64(stmt, 8),
                    parentCapUp: capUp,
                    parentCapDown: capDown
                ))
            }
            return clampRawHourlyProxyRows(rawRows)
        }
    }

    // MARK: - Low-level SQLite Upsert Helpers (Cached Prepared Statements)

    private func prepareOrReset(_ cached: inout OpaquePointer?, sql: String) -> OpaquePointer? {
        guard let db else { return nil }
        if let stmt = cached {
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
            return stmt
        }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        cached = stmt
        return stmt
    }

    @discardableResult
    private func upsertSampleMinuteRaw(ts: Int, locationId: String, bucket: TrafficBucket) -> Bool {
        let sql = """
        INSERT INTO samples_minute (ts, location_id, wan_up, wan_down, lan_up, lan_down, total_up, total_down, idle_wan_up, idle_wan_down)
        VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10)
        ON CONFLICT(ts, location_id) DO UPDATE SET
            wan_up = wan_up + excluded.wan_up,
            wan_down = wan_down + excluded.wan_down,
            lan_up = lan_up + excluded.lan_up,
            lan_down = lan_down + excluded.lan_down,
            total_up = total_up + excluded.total_up,
            total_down = total_down + excluded.total_down,
            idle_wan_up = idle_wan_up + excluded.idle_wan_up,
            idle_wan_down = idle_wan_down + excluded.idle_wan_down;
        """
        guard let stmt = prepareOrReset(&stmtUpsertMinute, sql: sql) else { return false }
        sqlite3_bind_int64(stmt, 1, Int64(ts))
        bindText(stmt, 2, locationId)
        bindU64(stmt, 3, bucket.wanUp)
        bindU64(stmt, 4, bucket.wanDown)
        bindU64(stmt, 5, bucket.lanUp)
        bindU64(stmt, 6, bucket.lanDown)
        bindU64(stmt, 7, bucket.totalUp)
        bindU64(stmt, 8, bucket.totalDown)
        bindU64(stmt, 9, bucket.idleWanUp)
        bindU64(stmt, 10, bucket.idleWanDown)
        return sqlite3_step(stmt) == SQLITE_DONE
    }

    @discardableResult
    private func upsertTotalsHourRaw(hourTs: Int, locationId: String, bucket: TrafficBucket) -> Bool {
        let sql = """
        INSERT INTO totals_hour (hour_ts, location_id, total_up, total_down, lan_up, lan_down, wan_up, wan_down, idle_wan_up, idle_wan_down)
        VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10)
        ON CONFLICT(hour_ts, location_id) DO UPDATE SET
            total_up = total_up + excluded.total_up,
            total_down = total_down + excluded.total_down,
            lan_up = lan_up + excluded.lan_up,
            lan_down = lan_down + excluded.lan_down,
            wan_up = wan_up + excluded.wan_up,
            wan_down = wan_down + excluded.wan_down,
            idle_wan_up = idle_wan_up + excluded.idle_wan_up,
            idle_wan_down = idle_wan_down + excluded.idle_wan_down;
        """
        guard let stmt = prepareOrReset(&stmtUpsertTotalsHour, sql: sql) else { return false }
        sqlite3_bind_int64(stmt, 1, Int64(hourTs))
        bindText(stmt, 2, locationId)
        bindU64(stmt, 3, bucket.totalUp)
        bindU64(stmt, 4, bucket.totalDown)
        bindU64(stmt, 5, bucket.lanUp)
        bindU64(stmt, 6, bucket.lanDown)
        bindU64(stmt, 7, bucket.wanUp)
        bindU64(stmt, 8, bucket.wanDown)
        bindU64(stmt, 9, bucket.idleWanUp)
        bindU64(stmt, 10, bucket.idleWanDown)
        return sqlite3_step(stmt) == SQLITE_DONE
    }

    @discardableResult
    private func upsertUsageHourRaw(hourTs: Int, locationId: String, rec: ProcessDeltaRecord) -> Bool {
        guard rec.wanUp > 0 || rec.wanDown > 0 || rec.lanUp > 0 || rec.lanDown > 0 else { return true }
        let sql = """
        INSERT INTO usage_hour (hour_ts, location_id, process, bundle_id, path, wan_up, wan_down, lan_up, lan_down, idle_wan_up)
        VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10)
        ON CONFLICT(hour_ts, location_id, process) DO UPDATE SET
            bundle_id = CASE WHEN excluded.bundle_id != '' THEN excluded.bundle_id ELSE usage_hour.bundle_id END,
            path = CASE WHEN excluded.path != '' THEN excluded.path ELSE usage_hour.path END,
            wan_up = usage_hour.wan_up + excluded.wan_up,
            wan_down = usage_hour.wan_down + excluded.wan_down,
            lan_up = usage_hour.lan_up + excluded.lan_up,
            lan_down = usage_hour.lan_down + excluded.lan_down,
            idle_wan_up = usage_hour.idle_wan_up + excluded.idle_wan_up;
        """
        guard let stmt = prepareOrReset(&stmtUpsertUsageHour, sql: sql) else { return false }
        sqlite3_bind_int64(stmt, 1, Int64(hourTs))
        bindText(stmt, 2, locationId)
        bindText(stmt, 3, rec.process)
        bindText(stmt, 4, rec.bundleId)
        bindText(stmt, 5, rec.path)
        bindU64(stmt, 6, rec.wanUp)
        bindU64(stmt, 7, rec.wanDown)
        bindU64(stmt, 8, rec.lanUp)
        bindU64(stmt, 9, rec.lanDown)
        bindU64(stmt, 10, rec.idleWanUp)
        return sqlite3_step(stmt) == SQLITE_DONE
    }

    @discardableResult
    private func upsertProxyAttributionHourRaw(hourTs: Int, locationId: String, rec: ProxyAttributionRecord) -> Bool {
        guard rec.estWanUp > 0 || rec.estWanDown > 0 else { return true }
        let sql = """
        INSERT INTO proxy_attribution_hour (hour_ts, location_id, proxy_process, app_process, bundle_id, path, est_wan_up, est_wan_down, est_idle_wan_up)
        VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)
        ON CONFLICT(hour_ts, location_id, proxy_process, app_process) DO UPDATE SET
            bundle_id = CASE WHEN excluded.bundle_id != '' THEN excluded.bundle_id ELSE proxy_attribution_hour.bundle_id END,
            path = CASE WHEN excluded.path != '' THEN excluded.path ELSE proxy_attribution_hour.path END,
            est_wan_up = proxy_attribution_hour.est_wan_up + excluded.est_wan_up,
            est_wan_down = proxy_attribution_hour.est_wan_down + excluded.est_wan_down,
            est_idle_wan_up = proxy_attribution_hour.est_idle_wan_up + excluded.est_idle_wan_up;
        """
        guard let stmt = prepareOrReset(&stmtUpsertProxyAttr, sql: sql) else { return false }
        sqlite3_bind_int64(stmt, 1, Int64(hourTs))
        bindText(stmt, 2, locationId)
        bindText(stmt, 3, rec.proxyProcess)
        bindText(stmt, 4, rec.appProcess)
        bindText(stmt, 5, rec.bundleId)
        bindText(stmt, 6, rec.path)
        bindU64(stmt, 7, rec.estWanUp)
        bindU64(stmt, 8, rec.estWanDown)
        bindU64(stmt, 9, rec.estIdleWanUp)
        return sqlite3_step(stmt) == SQLITE_DONE
    }

    @discardableResult
    private func upsertDestinationHourRaw(hourTs: Int, locationId: String, rec: DestinationDeltaRecord) -> Bool {
        guard rec.wanUp > 0 || rec.wanDown > 0 else { return true }
        let sql = """
        INSERT INTO destinations_hour (hour_ts, location_id, dest_key, service_name, is_proxied, app_process, bundle_id, wan_up, wan_down, first_seen_ts, last_seen_ts)
        VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11)
        ON CONFLICT(hour_ts, location_id, dest_key, app_process) DO UPDATE SET
            service_name = CASE WHEN excluded.service_name != '' THEN excluded.service_name ELSE destinations_hour.service_name END,
            is_proxied = MAX(destinations_hour.is_proxied, excluded.is_proxied),
            bundle_id = CASE WHEN excluded.bundle_id != '' THEN excluded.bundle_id ELSE destinations_hour.bundle_id END,
            wan_up = destinations_hour.wan_up + excluded.wan_up,
            wan_down = destinations_hour.wan_down + excluded.wan_down,
            first_seen_ts = MIN(destinations_hour.first_seen_ts, excluded.first_seen_ts),
            last_seen_ts = MAX(destinations_hour.last_seen_ts, excluded.last_seen_ts);
        """
        guard let stmt = prepareOrReset(&stmtUpsertDestHour, sql: sql) else { return false }
        sqlite3_bind_int64(stmt, 1, Int64(hourTs))
        bindText(stmt, 2, locationId)
        bindText(stmt, 3, rec.destKey)
        bindText(stmt, 4, rec.serviceName)
        sqlite3_bind_int(stmt, 5, rec.isProxied ? 1 : 0)
        bindText(stmt, 6, rec.appProcess)
        bindText(stmt, 7, rec.bundleId)
        bindU64(stmt, 8, rec.wanUp)
        bindU64(stmt, 9, rec.wanDown)
        sqlite3_bind_int64(stmt, 10, Int64(rec.seenTs))
        sqlite3_bind_int64(stmt, 11, Int64(rec.seenTs))
        return sqlite3_step(stmt) == SQLITE_DONE
    }

    private func getMetaRaw(_ key: String) -> String? {
        withReadConnection(nil) { db in
            let sql = "SELECT value FROM meta WHERE key = ?1;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, key)
            if sqlite3_step(stmt) == SQLITE_ROW {
                return colText(stmt, 0)
            }
            return nil
        }
    }

    private func setMetaRaw(_ key: String, _ value: String) {
        _ = setMetaCheckedRaw(key, value)
    }

    @discardableResult
    private func setMetaCheckedRaw(_ key: String, _ value: String) -> Bool {
        guard let db else { return false }
        let sql = "INSERT INTO meta (key, value) VALUES (?1, ?2) ON CONFLICT(key) DO UPDATE SET value = excluded.value;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, key)
        bindText(stmt, 2, value)
        return sqlite3_step(stmt) == SQLITE_DONE
    }

    @discardableResult
    private func execParameterizedRaw(_ sql: String, params: [String]) -> Bool {
        guard let db else { return false }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(stmt) }
        for (i, p) in params.enumerated() {
            bindText(stmt, Int32(i + 1), p)
        }
        return sqlite3_step(stmt) == SQLITE_DONE
    }

    private func execRaw(_ sql: String) {
        _ = execCheckedRaw(sql)
    }

    @discardableResult
    private func execCheckedRaw(_ sql: String) -> Bool {
        guard let db else { return false }
        return sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK
    }

    private func bindText(_ stmt: OpaquePointer?, _ idx: Int32, _ text: String) {
        _ = text.withCString { cStr in
            sqlite3_bind_text(stmt, idx, cStr, -1, SQLITE_TRANSIENT_DESTRUCTOR)
        }
    }

    private func bindU64(_ stmt: OpaquePointer?, _ idx: Int32, _ value: UInt64) {
        let clamped = min(value, UInt64(Int64.max))
        sqlite3_bind_int64(stmt, idx, Int64(clamped))
    }

    private func colU64(_ stmt: OpaquePointer?, _ idx: Int32) -> UInt64 {
        let v = sqlite3_column_int64(stmt, idx)
        return v > 0 ? UInt64(v) : 0
    }

    private func colText(_ stmt: OpaquePointer?, _ idx: Int32) -> String {
        guard let c = sqlite3_column_text(stmt, idx) else { return "" }
        return String(cString: c)
    }
}
