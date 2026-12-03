import Foundation
import UserNotifications

/// 流量告警与 A9 每日/每周摘要通知管理器（支持持续超速检测、每周期单次配额 80%/100% 持久化预警、独立热点看门狗、每日 09:00 昨日摘要与 ISO 周报）
@MainActor
final class AlertManager {
    private weak var appState: AppState?
    private var highUploadBeganAt: Date? = nil
    private var highUploadLastAboveAt: Date? = nil
    private var hotspotHogBeganAt: Date? = nil
    private var lastHotspotHogName: String = ""
    private var lastSentByCategory: [String: Date] = [:]
    private var firedQuotaCategories: Set<String> = []
    private var lastDigestCheckAt: Date = .distantPast
    private var dailyDigestInFlight = false
    private var weeklyDigestInFlight = false
    private var authRequested = false

    private let debounceInterval: TimeInterval = 30 * 60   // 30 分钟去抖
    private let highUploadDipGraceSeconds: TimeInterval = 6.0  // 1-tick (6s) 瞬时波动容差

    init(appState: AppState) {
        self.appState = appState
        self.firedQuotaCategories = appState.db.loadFiredQuotaCategories()
        appState.onAlertCheckRequested = { [weak self] wanUpRate, today, cycle in
            self?.evaluate(wanUpRate: wanUpRate, today: today, cycle: cycle)
        }
        appState.onResetAlertStateRequested = { [weak self] in
            self?.resetRuntimeState()
        }
    }

    func resetRuntimeState() {
        highUploadBeganAt = nil
        highUploadLastAboveAt = nil
        hotspotHogBeganAt = nil
        lastHotspotHogName = ""
        lastSentByCategory.removeAll()
        firedQuotaCategories.removeAll()
        dailyDigestInFlight = false
        weeklyDigestInFlight = false
        lastDigestCheckAt = .distantPast
        appState?.db.clearFiredQuotaAlertsAsync()
    }

    func requestAuthorizationIfNeeded() {
        guard !authRequested, canUseUserNotifications else { return }
        authRequested = true
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    private var canUseUserNotifications: Bool {
        Bundle.main.bundleURL.pathExtension == "app" && Bundle.main.bundleIdentifier != nil
    }

    func evaluate(wanUpRate: Double, today: TrafficBucket, cycle: TrafficBucket) {
        guard let appState else { return }
        let cfg = appState.settings
        let now = Date()

        if cfg.alertsEnabled || cfg.hotspotGuardEnabled || cfg.dailySummaryNotificationEnabled || cfg.weeklySummaryNotificationEnabled {
            requestAuthorizationIfNeeded()
        }

        // 0. A9 定时摘要检查（每 5 分钟检查一次是否已过早上 09:00）
        if (cfg.dailySummaryNotificationEnabled || cfg.weeklySummaryNotificationEnabled),
           now.timeIntervalSince(lastDigestCheckAt) >= 300 {
            lastDigestCheckAt = now
            maybeSendDailyAndWeeklyDigests(now: now, cfg: cfg)
        }

        // 1. 持续高上传告警（仅受 alertsEnabled 控制，允许 6s 单拍波动容差）
        if cfg.alertsEnabled {
            let wanMbps = wanUpRate * 8.0 / 1_000_000.0
            if cfg.uploadAlertThresholdMbps > 0 && wanMbps >= cfg.uploadAlertThresholdMbps {
                let start = highUploadBeganAt ?? now
                highUploadBeganAt = start
                highUploadLastAboveAt = now
                let requiredSec = Double(max(1, cfg.uploadAlertDurationMinutes)) * 60.0
                if now.timeIntervalSince(start) >= requiredSec {
                    if !appState.isUploadAlertActive {
                        appState.isUploadAlertActive = true
                    }
                    sendDebounced(
                        categoryKey: "sustained_wan_upload",
                        title: "上传速率持续偏高",
                        body: String(
                            format: "公网上传已连续 %d 分钟超过 %.1f Mbps（当前 %.1f Mbps），建议检查后台活跃应用。",
                            cfg.uploadAlertDurationMinutes,
                            cfg.uploadAlertThresholdMbps,
                            wanMbps
                        ),
                        now: now
                    )
                }
            } else if let lastAbove = highUploadLastAboveAt, now.timeIntervalSince(lastAbove) <= highUploadDipGraceSeconds {
                // 6 秒容差窗口内暂不清零计时起点，防止单拍采样抖动打断连续超速计时
            } else {
                highUploadBeganAt = nil
                highUploadLastAboveAt = nil
                if appState.isUploadAlertActive {
                    appState.isUploadAlertActive = false
                }
            }
        } else {
            highUploadBeganAt = nil
            highUploadLastAboveAt = nil
            if appState.isUploadAlertActive {
                appState.isUploadAlertActive = false
            }
        }

        // 2. 日/月配额 80%、100% 通知（每自然日/每账单周期最多触发一次，SQLite meta 跨重启持久化去重）
        if cfg.alertsEnabled && cfg.quotaAlertEnabled {
            let todayKey = Fmt.dayKeyFormatter.string(from: now)
            let cycleRange = TimeBucket.billingCycleRange(now: now, startDay: cfg.billingStartDay)
            let cycleKey = Fmt.dayKeyFormatter.string(from: cycleRange.start)

            if let mUpGB = cfg.monthlyWanUploadQuotaGB, mUpGB > 0 {
                checkQuotaThreshold(
                    usedBytes: cycle.wanUp,
                    quotaGB: mUpGB,
                    scopeName: "本周期公网上传",
                    keyPrefix: "cycle_wan_up_\(cycleKey)",
                    now: now
                )
            }

            if let mDownGB = cfg.monthlyWanDownloadQuotaGB, mDownGB > 0 {
                checkQuotaThreshold(
                    usedBytes: cycle.wanDown,
                    quotaGB: mDownGB,
                    scopeName: "本周期公网下载",
                    keyPrefix: "cycle_wan_down_\(cycleKey)",
                    now: now
                )
            }

            if let dUpGB = cfg.dailyWanUploadQuotaGB, dUpGB > 0 {
                checkQuotaThreshold(
                    usedBytes: today.wanUp,
                    quotaGB: dUpGB,
                    scopeName: "今日公网上传",
                    keyPrefix: "day_wan_up_\(todayKey)",
                    now: now
                )
            }
        }

        // 3. 手机热点防偷跑看门狗（独立受 hotspotGuardEnabled 控制，绝不被 quotaAlertEnabled == false 提前截断）
        checkHotspotSessionThreshold(appState: appState, cfg: cfg, now: now)
    }

    private func checkHotspotSessionThreshold(appState: AppState, cfg: AppSettingsData, now: Date) {
        guard cfg.hotspotGuardEnabled && appState.isHotspotActive else {
            hotspotHogBeganAt = nil
            lastHotspotHogName = ""
            return
        }

        let sessionTotal = appState.sessionUpBytes &+ appState.sessionDownBytes
        let alertBytes = max(20.0, cfg.hotspotSessionAlertMB) * 1_000_000.0
        let sessionStamp = Int(appState.sessionStartedAt.timeIntervalSince1970)
        if Double(sessionTotal) >= alertBytes {
            sendDebounced(
                categoryKey: "hotspot_cap_\(sessionStamp)",
                title: "个人热点用量提醒",
                body: "本次热点连接已使用 \(Fmt.bytes(sessionTotal))（↑\(Fmt.bytes(appState.sessionUpBytes)) · ↓\(Fmt.bytes(appState.sessionDownBytes))），请留意套餐余量。",
                now: now
            )
        }

        if let hog = appState.hotspotHogCandidate {
            if lastHotspotHogName != hog.displayName {
                lastHotspotHogName = hog.displayName
                hotspotHogBeganAt = now
            }
            let started = hotspotHogBeganAt ?? now
            hotspotHogBeganAt = started
            if now.timeIntervalSince(started) >= 16.0 {
                sendDebounced(
                    categoryKey: "hotspot_hog_\(hog.displayName)",
                    title: "热点下检测到高流量应用",
                    body: "「\(hog.displayName)」正在使用热点高速传输（\(Fmt.menuRate(hog.totalRate))），可在菜单栏中快捷退出。",
                    now: now
                )
            }
        } else {
            hotspotHogBeganAt = nil
            lastHotspotHogName = ""
        }
    }

    // MARK: - A9 每日早上 9 点昨日摘要 & ISO 周报推送（支持代理归因合并与权限核验后落戳）

    private static func isoYearWeekString(for date: Date, calendar: Calendar) -> String {
        var isoCal = Calendar(identifier: .iso8601)
        isoCal.timeZone = calendar.timeZone
        let year = isoCal.component(.yearForWeekOfYear, from: date)
        let week = isoCal.component(.weekOfYear, from: date)
        return String(format: "%04d-W%02d", year, week)
    }

    private func maybeSendDailyAndWeeklyDigests(now: Date, cfg: AppSettingsData) {
        guard canUseUserNotifications, let appState else { return }
        let cal = Calendar.autoupdatingCurrent
        let hour = cal.component(.hour, from: now)
        guard hour >= 9 else { return }

        let todayKey = Fmt.dayKeyFormatter.string(from: now)
        let isoWeekKey = Self.isoYearWeekString(for: now, calendar: cal)
        let locFilter = appState.locationFilter
        let overrides = cfg.appCategoryOverrides
        let todayStartDate = cal.startOfDay(for: now)
        let todayStart = Int(todayStartDate.timeIntervalSince1970)

        UNUserNotificationCenter.current().getNotificationSettings { [weak self] settings in
            let isAuthorized = settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional
            guard isAuthorized else { return }
            DispatchQueue.main.async {
                guard let self, let appState = self.appState else { return }

                if cfg.dailySummaryNotificationEnabled && !self.dailyDigestInFlight {
                    self.dailyDigestInFlight = true
                    appState.db.getMetaStringAsync("last_daily_digest_day") { [weak self] lastDay in
                        guard let self, let appState = self.appState else { return }
                        guard lastDay != todayKey else {
                            self.dailyDigestInFlight = false
                            return
                        }
                        let yStartDate = cal.date(byAdding: .day, value: -1, to: todayStartDate) ?? todayStartDate.addingTimeInterval(-86400)
                        let yStart = Int(yStartDate.timeIntervalSince1970)
                        appState.db.runExportOnBackgroundQueue(work: { db -> (TrafficBucket, String, Int) in
                            let tot = db.queryTotalsRaw(from: yStart, to: todayStart, locationFilter: locFilter)
                            let rawApps = db.queryAppUsageRaw(from: yStart, to: todayStart, locationFilter: locFilter, categoryOverrides: overrides)
                            let proxyAttrs = db.queryProxyAttributionRaw(from: yStart, to: todayStart, locationFilter: locFilter)
                            let merged = ProxyAttributionEngine.merge(rawProcs: rawApps, proxyAttrs: proxyAttrs, overrides: overrides)
                            let evs = db.queryUploadEventsRaw(from: yStart, to: todayStart, locationFilter: locFilter)
                            let topName = merged.byUpload.first?.displayName ?? merged.allActive.first?.displayName ?? "无"
                            return (tot, topName, evs.count)
                        }, completion: { [weak self] res in
                            guard let self else { return }
                            self.deliverVerifiedNotification(
                                identifier: "netmeter.daily.\(todayKey)",
                                title: "昨日流量摘要",
                                body: "昨日公网上传 \(Fmt.bytes(res.0.wanUp))（空闲 \(Fmt.bytes(res.0.idleWanUp))），主要应用：\(res.1)，高上传事件 \(res.2) 次。"
                            ) { delivered in
                                if delivered {
                                    self.appState?.db.setMetaStringAsync("last_daily_digest_day", todayKey)
                                }
                                self.dailyDigestInFlight = false
                            }
                        })
                    }
                }

                if cfg.weeklySummaryNotificationEnabled && !self.weeklyDigestInFlight {
                    self.weeklyDigestInFlight = true
                    appState.db.getMetaStringAsync("last_weekly_digest_day") { [weak self] lastWeekVal in
                        guard let self, let appState = self.appState else { return }
                        // 同时兼容旧版按周一日期键与新版 ISO 年周键（YYYY-Www），周二唤醒也能自动补发本周周报
                        guard lastWeekVal != isoWeekKey && lastWeekVal != todayKey else {
                            self.weeklyDigestInFlight = false
                            return
                        }
                        let wStartDate = cal.date(byAdding: .day, value: -7, to: todayStartDate) ?? todayStartDate.addingTimeInterval(-7 * 86400)
                        let wStart = Int(wStartDate.timeIntervalSince1970)
                        appState.db.runExportOnBackgroundQueue(work: { db -> (TrafficBucket, String, Int) in
                            let tot = db.queryTotalsRaw(from: wStart, to: todayStart, locationFilter: locFilter)
                            let rawApps = db.queryAppUsageRaw(from: wStart, to: todayStart, locationFilter: locFilter, categoryOverrides: overrides)
                            let proxyAttrs = db.queryProxyAttributionRaw(from: wStart, to: todayStart, locationFilter: locFilter)
                            let merged = ProxyAttributionEngine.merge(rawProcs: rawApps, proxyAttrs: proxyAttrs, overrides: overrides)
                            let evs = db.queryUploadEventsRaw(from: wStart, to: todayStart, locationFilter: locFilter)
                            let topName = merged.byUpload.first?.displayName ?? merged.allActive.first?.displayName ?? "无"
                            return (tot, topName, evs.count)
                        }, completion: { [weak self] res in
                            guard let self else { return }
                            self.deliverVerifiedNotification(
                                identifier: "netmeter.weekly.\(isoWeekKey)",
                                title: "上周流量摘要",
                                body: "近 7 日公网上传 \(Fmt.bytes(res.0.wanUp))、下载 \(Fmt.bytes(res.0.wanDown))，主要应用：\(res.1)，高上传事件 \(res.2) 次。"
                            ) { delivered in
                                if delivered {
                                    self.appState?.db.setMetaStringAsync("last_weekly_digest_day", isoWeekKey)
                                }
                                self.weeklyDigestInFlight = false
                            }
                        })
                    }
                }
            }
        }
    }

    private func checkQuotaThreshold(
        usedBytes: UInt64,
        quotaGB: Double,
        scopeName: String,
        keyPrefix: String,
        now: Date
    ) {
        let quotaBytes = quotaGB * 1_000_000_000.0
        guard quotaBytes > 0 else { return }
        let ratio = Double(usedBytes) / quotaBytes
        let key80 = "\(keyPrefix)_80"
        let key100 = "\(keyPrefix)_100"

        if ratio >= 1.0 {
            guard !hasQuotaAlertFired(key100) else { return }
            markQuotaAlertFired(key80, now: now)
            markQuotaAlertFired(key100, now: now)
            deliverImmediateNotification(
                identifier: "netmeter.\(key100)",
                title: "\(scopeName)已达配额上限",
                body: "已使用 \(Fmt.bytes(usedBytes))，达配额 \(String(format: "%.1f GB", quotaGB))（\(String(format: "%.0f%%", ratio * 100))）。"
            )
        } else if ratio >= 0.8 {
            guard !hasQuotaAlertFired(key80) && !hasQuotaAlertFired(key100) else { return }
            markQuotaAlertFired(key80, now: now)
            deliverImmediateNotification(
                identifier: "netmeter.\(key80)",
                title: "\(scopeName)已达配额 80%",
                body: "已使用 \(Fmt.bytes(usedBytes))，达配额 \(String(format: "%.1f GB", quotaGB)) 的 \(String(format: "%.0f%%", ratio * 100))。"
            )
        }
    }

    private func hasQuotaAlertFired(_ categoryKey: String) -> Bool {
        if firedQuotaCategories.contains(categoryKey) {
            return true
        }
        if let persisted = appState?.db.getMeta("quota_fired_\(categoryKey)"), !persisted.isEmpty {
            firedQuotaCategories.insert(categoryKey)
            return true
        }
        return false
    }

    private func markQuotaAlertFired(_ categoryKey: String, now: Date) {
        firedQuotaCategories.insert(categoryKey)
        appState?.db.setMeta("quota_fired_\(categoryKey)", String(Int(now.timeIntervalSince1970)))
    }

    private func sendDebounced(categoryKey: String, title: String, body: String, now: Date) {
        if let last = lastSentByCategory[categoryKey], now.timeIntervalSince(last) < debounceInterval {
            return
        }
        lastSentByCategory[categoryKey] = now
        deliverImmediateNotification(
            identifier: "netmeter.\(categoryKey).\(Int(now.timeIntervalSince1970))",
            title: title,
            body: body
        )
    }

    private func deliverImmediateNotification(identifier: String, title: String, body: String) {
        deliverVerifiedNotification(identifier: identifier, title: title, body: body, completion: nil)
    }

    private func deliverVerifiedNotification(
        identifier: String,
        title: String,
        body: String,
        completion: (@MainActor @Sendable (Bool) -> Void)?
    ) {
        guard canUseUserNotifications else {
            completion?(false)
            return
        }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default

        let req = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req) { error in
            if let completion {
                DispatchQueue.main.async {
                    completion(error == nil)
                }
            }
        }
    }
}
