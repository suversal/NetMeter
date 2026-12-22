import Foundation
import UserNotifications

/// 流量告警与 A9 每日/每周摘要通知管理器（支持持续超速检测、每周期单次配额 80%/100% 持久化预警、独立热点看门狗、每日 09:00 昨日摘要与 ISO 周报）
@MainActor
final class AlertManager {
    typealias NotificationSubmission = @MainActor (
        _ identifier: String, _ title: String, _ body: String, _ completion: (@MainActor @Sendable (Bool) -> Void)?
    ) -> Void
    private let submitNotification: NotificationSubmission?
    private weak var appState: AppState?
    private var highUploadBeganAt: Date? = nil
    private var highUploadLastAboveAt: Date? = nil
    private var hotspotHogBeganAt: Date? = nil
    private var lastHotspotHogName: String = ""
    private var lastSentByCategory: [String: Date] = [:]
    private var firedQuotaCategories: Set<String> = []
    // 同一配额的 80% 和 100% 串行提交；重置统计后旧回调无法再写入新状态。
    private var pendingQuotaRequests: [String: UUID] = [:]
    private var quotaRetryAfter: [String: Date] = [:]
    private var lastDigestCheckAt: Date = .distantPast
    private var dailyDigestInFlight = false
    private var weeklyDigestInFlight = false
    private var authRequested = false

    // 6 项智能场景提醒状态
    private struct TransferTracker {
        var startedAt: Date? = nil
        var lastTickAt: Date? = nil
        var lowSinceAt: Date? = nil
        var accumBytes: Double = 0
        var peakRate: Double = 0
    }
    private var wasUserIdle: Bool = false
    private var idleBeganAt: Date? = nil
    private var idleStartWanUp: UInt64 = 0
    private var idleStartWanDown: UInt64 = 0
    private var downTransfer = TransferTracker()
    private var upTransfer = TransferTracker()
    private var lastObservedProxyCountry: String = ""
    private var lastObservedProxyIP: String = ""
    private var knownAlertSSIDs: Set<String> = []
    private var ssidBaselineLoaded: Bool = false
    private var notifiedHeavyNewProcs = TrafficAppHistory()
    private var heavyAlertDay: Int?
    private var offlineBeganAt: Date? = nil
    private var cachedQuotaDayStart: Int = -1
    private var cachedQuotaDayEnd: Int = -1
    private var cachedQuotaTodayKey: String = ""
    private var cachedQuotaBillingDay: Int = -1
    private var cachedQuotaCycleKey: String = ""
    private var lastAIDriftCheckAt: Date = .distantPast

    private let debounceInterval: TimeInterval = 30 * 60   // 30 分钟去抖
    private let highUploadDipGraceSeconds: TimeInterval = 6.0  // 1-tick (6s) 瞬时波动容差

    init(appState: AppState, submitNotification: NotificationSubmission? = nil) {
        self.submitNotification = submitNotification
        self.appState = appState
        self.firedQuotaCategories = appState.db.loadFiredQuotaCategories()
        appState.onAlertCheckRequested = { [weak self] wanUpRate, today, cycle in
            self?.evaluate(wanUpRate: wanUpRate, today: today, cycle: cycle)
        }
        appState.onSmartAlertCheckRequested = { [weak self] snap, idleUp, idleDown in
            self?.evaluateSmartScenarios(snap: snap, todayIdleWanUp: idleUp, todayIdleWanDown: idleDown)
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
        pendingQuotaRequests.removeAll()
        quotaRetryAfter.removeAll()
        dailyDigestInFlight = false
        weeklyDigestInFlight = false
        lastDigestCheckAt = .distantPast
        wasUserIdle = false
        idleBeganAt = nil
        idleStartWanUp = 0
        idleStartWanDown = 0
        downTransfer = TransferTracker()
        upTransfer = TransferTracker()
        lastObservedProxyCountry = ""
        lastObservedProxyIP = ""
        notifiedHeavyNewProcs = TrafficAppHistory()
        heavyAlertDay = nil
        offlineBeganAt = nil
        appState?.db.clearFiredQuotaAlertsAsync()
    }

    func requestAuthorizationIfNeeded() {
        guard submitNotification == nil, !authRequested, canUseUserNotifications else { return }
        authRequested = true
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    private var canUseUserNotifications: Bool {
        Bundle.main.bundleURL.pathExtension == "app" && Bundle.main.bundleIdentifier != nil
    }

    private func checkNotificationAuthorization(_ completion: @escaping @MainActor @Sendable (Bool) -> Void) {
        if submitNotification != nil { completion(true); return }
        guard canUseUserNotifications else { completion(false); return }
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            let allowed = settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional
            DispatchQueue.main.async { completion(allowed) }
        }
    }

    func evaluate(wanUpRate: Double, today: TrafficBucket?, cycle: TrafficBucket?, now: Date = Date()) {
        guard let appState else { return }
        let cfg = appState.settings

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
        if cfg.alertsEnabled && cfg.quotaAlertEnabled, let today, let cycle {
            let tsSec = Int(now.timeIntervalSince1970)
            if tsSec < cachedQuotaDayStart || tsSec >= cachedQuotaDayEnd || cachedQuotaBillingDay != cfg.billingStartDay {
                cachedQuotaDayStart = TimeBucket.startOfDay(now)
                quotaRetryAfter = quotaRetryAfter.filter { $0.value > now }
                cachedQuotaDayEnd = TimeBucket.endOfDay(now)
                cachedQuotaTodayKey = Fmt.dayKeyFormatter.string(from: now)
                cachedQuotaBillingDay = cfg.billingStartDay
                let cycleRange = TimeBucket.billingCycleRange(now: now, startDay: cfg.billingStartDay)
                cachedQuotaCycleKey = Fmt.dayKeyFormatter.string(from: cycleRange.start)
            }
            let todayKey = cachedQuotaTodayKey
            let cycleKey = cachedQuotaCycleKey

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

        // 严格只读取当前会话的实时字节，绝不与上一会话可能未刷新的 UI 值取 max（修复 #7）
        let realUp = appState.currentSessionUpBytes
        let realDown = appState.currentSessionDownBytes
        let sessionTotal = realUp &+ realDown
        let alertBytes = max(20.0, cfg.hotspotSessionAlertMB) * 1_000_000.0
        if Double(sessionTotal) >= alertBytes {
            sendDebounced(
                categoryKey: "hotspot_cap_\(appState.sessionID)",
                title: "个人热点用量提醒",
                body: "本次热点连接已使用 \(Fmt.bytes(sessionTotal))（↑\(Fmt.bytes(realUp)) · ↓\(Fmt.bytes(realDown))），请留意套餐余量。",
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
        guard let appState else { return }
        let cal = Calendar.autoupdatingCurrent
        let hour = cal.component(.hour, from: now)
        guard hour >= 9 else { return }

        let todayKey = Fmt.dayKeyFormatter.string(from: now)
        let isoWeekKey = Self.isoYearWeekString(for: now, calendar: cal)
        let locFilter = appState.locationFilter
        let overrides = cfg.appCategoryOverrides
        let todayStartDate = cal.startOfDay(for: now)
        let todayStart = Int(todayStartDate.timeIntervalSince1970)

        checkNotificationAuthorization { [weak self] isAuthorized in
            guard isAuthorized else { return }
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

        let atLimit = ratio >= 1
        let key = atLimit ? key100 : key80
        guard ratio >= 0.8, pendingQuotaRequests[keyPrefix] == nil,
              now >= (quotaRetryAfter[key] ?? .distantPast),
              !hasQuotaAlertFired(key), atLimit || !hasQuotaAlertFired(key100) else { return }

        let requestID = UUID()
        pendingQuotaRequests[keyPrefix] = requestID
        deliverVerifiedNotification(
            identifier: "netmeter.\(key)",
            title: atLimit ? "\(scopeName)已达配额上限" : "\(scopeName)已达配额 80%",
            body: "已使用 \(Fmt.bytes(usedBytes))，达配额 \(String(format: "%.1f GB", quotaGB)) 的 \(String(format: "%.0f%%", ratio * 100))。"
        ) { [weak self] accepted in
            guard let self, self.pendingQuotaRequests[keyPrefix] == requestID else { return }
            self.pendingQuotaRequests[keyPrefix] = nil
            guard accepted else {
                self.quotaRetryAfter[key] = now.addingTimeInterval(60)
                return
            }
            self.quotaRetryAfter[key] = nil
            if atLimit { self.markQuotaAlertFired(key100, now: now) }
            self.markQuotaAlertFired(key80, now: now)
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

    // MARK: - 6 项智能场景贴心提醒

    func evaluateSmartScenarios(snap: CollectorLiveSnapshot, todayIdleWanUp: UInt64, todayIdleWanDown: UInt64) {
        guard let appState else { return }
        let cfg = appState.settings
        let now = snap.timestamp

        if cfg.alertIdleSummaryEnabled
            || cfg.alertLargeTransferDoneEnabled
            || cfg.alertAIRouteDriftEnabled
            || cfg.alertNewPublicWifiEnabled
            || cfg.alertNewProcessHeavyTrafficEnabled
            || cfg.alertNetworkRecoveryEnabled {
            requestAuthorizationIfNeeded()
        }

        if cfg.alertIdleSummaryEnabled {
            evaluateIdleSummary(isIdle: snap.isUserIdle, idleUp: todayIdleWanUp, idleDown: todayIdleWanDown, now: now)
        }
        if cfg.alertLargeTransferDoneEnabled {
            evaluateLargeTransfer(
                tracker: &downTransfer,
                rate: snap.totalDownRate,
                startThreshold: 2_000_000,
                endThreshold: 150_000,
                minBytes: 300 * 1024 * 1024,
                isDownload: true,
                now: now
            )
            evaluateLargeTransfer(
                tracker: &upTransfer,
                rate: snap.wanUpRate,
                startThreshold: 1_500_000,
                endThreshold: 120_000,
                minBytes: 200 * 1024 * 1024,
                isDownload: false,
                now: now
            )
        }
        if cfg.alertAIRouteDriftEnabled {
            evaluateAIRouteDrift(appState: appState, snap: snap, now: now)
        }
        if cfg.alertNewPublicWifiEnabled {
            evaluateNewPublicWifi(appState: appState, snap: snap, now: now)
        }
        if cfg.alertNewProcessHeavyTrafficEnabled {
            evaluateNewHeavyProcess(appState: appState, snap: snap, now: now)
        }
        if cfg.alertNetworkRecoveryEnabled {
            evaluateNetworkRecovery(snap: snap, now: now)
        }
    }

    private func evaluateIdleSummary(isIdle: Bool, idleUp: UInt64, idleDown: UInt64, now: Date) {
        if isIdle {
            if !wasUserIdle {
                wasUserIdle = true
                idleBeganAt = now
                idleStartWanUp = idleUp
                idleStartWanDown = idleDown
            }
            return
        }
        guard wasUserIdle else { return }
        wasUserIdle = false
        defer { idleBeganAt = nil }
        guard let began = idleBeganAt else { return }
        let awaySeconds = now.timeIntervalSince(began)
        guard awaySeconds >= 180 else { return }
        let upDelta = idleUp >= idleStartWanUp ? (idleUp - idleStartWanUp) : 0
        let downDelta = idleDown >= idleStartWanDown ? (idleDown - idleStartWanDown) : 0
        let totalDelta = upDelta &+ downDelta
        guard totalDelta >= 100 * 1024 * 1024 else { return }
        let mins = max(1, Int(awaySeconds / 60.0))
        sendDebounced(
            categoryKey: "idle_summary",
            title: "离开期间后台流量摘要",
            body: "你离开的 \(mins) 分钟内，后台共消耗 \(Fmt.bytes(totalDelta)) 公网流量（上传 \(Fmt.bytes(upDelta)) / 下载 \(Fmt.bytes(downDelta))）。",
            now: now
        )
    }

    private func evaluateLargeTransfer(
        tracker: inout TransferTracker,
        rate: Double,
        startThreshold: Double,
        endThreshold: Double,
        minBytes: Double,
        isDownload: Bool,
        now: Date
    ) {
        let dt = tracker.lastTickAt.map { min(5.0, max(0.2, now.timeIntervalSince($0))) } ?? 1.0
        tracker.lastTickAt = now

        if rate >= startThreshold {
            if tracker.startedAt == nil {
                tracker.startedAt = now
                tracker.accumBytes = 0
                tracker.peakRate = 0
            }
            tracker.lowSinceAt = nil
            tracker.accumBytes += rate * dt
            if rate > tracker.peakRate { tracker.peakRate = rate }
            return
        }

        guard let started = tracker.startedAt else { return }
        if rate >= endThreshold {
            tracker.lowSinceAt = nil
            tracker.accumBytes += rate * dt
            return
        }

        let lowStart = tracker.lowSinceAt ?? now
        tracker.lowSinceAt = lowStart
        guard now.timeIntervalSince(lowStart) >= 15.0 else { return }

        let duration = lowStart.timeIntervalSince(started)
        let bytes = tracker.accumBytes
        let peak = tracker.peakRate
        tracker.startedAt = nil
        tracker.lowSinceAt = nil
        tracker.accumBytes = 0
        tracker.peakRate = 0

        guard duration >= 25.0, bytes >= minBytes else { return }
        let kind = isDownload ? "下载" : "上传"
        sendDebounced(
            categoryKey: isDownload ? "large_download_done" : "large_upload_done",
            title: "大文件\(kind)已完成",
            body: "本轮持续高速\(kind)已结束，累计约 \(Fmt.bytes(UInt64(bytes)))（峰值 \(Fmt.menuRate(peak))）。",
            now: now
        )
    }

    private func evaluateAIRouteDrift(appState: AppState, snap: CollectorLiveSnapshot, now: Date) {
        guard now.timeIntervalSince(lastAIDriftCheckAt) >= 5.0 else { return }
        lastAIDriftCheckAt = now
        let diag = appState.diagnostics
        let ip = diag.proxyPublicIP
        guard !ip.isEmpty, ip != "检测中…", ip != "查询中…",
              let country = diag.proxyGeoBadge?.displayText, !country.isEmpty else {
            return
        }
        let hasActiveAI = !appState.aiGuard.watchedProcesses.isEmpty || snap.activeConnections.contains { conn in
            let p = conn.process.lowercased()
            let h = conn.remoteHostname.lowercased()
            return p.contains("claude") || p.contains("chatgpt")
                || h.contains("anthropic") || h.contains("claude.ai")
                || h.contains("openai") || h.contains("chatgpt.com")
        }
        let prevCountry = lastObservedProxyCountry
        lastObservedProxyCountry = country
        lastObservedProxyIP = ip
        guard hasActiveAI, !prevCountry.isEmpty, prevCountry != country else { return }
        sendDebounced(
            categoryKey: "ai_route_drift",
            title: "AI 出口地区发生切换",
            body: "检测到活跃 AI 会话期间代理出口由 \(prevCountry) 切换至 \(country)（\(ip)），请注意风控。",
            now: now
        )
    }

    private func evaluateNewPublicWifi(appState: AppState, snap: CollectorLiveSnapshot, now: Date) {
        if !ssidBaselineLoaded {
            ssidBaselineLoaded = true
            for loc in appState.knownLocations where !loc.ssid.isEmpty {
                knownAlertSSIDs.insert(loc.ssid)
            }
            if let saved = appState.db.getMeta("alert_seen_ssids"), !saved.isEmpty {
                for s in saved.split(separator: "\n") {
                    knownAlertSSIDs.insert(String(s))
                }
            }
        }
        let ssid = snap.networkSummary.ssid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ssid.isEmpty, !appState.isHotspotActive else { return }
        guard !knownAlertSSIDs.contains(ssid) else { return }
        let hadPriorSSID = !knownAlertSSIDs.isEmpty
        knownAlertSSIDs.insert(ssid)
        appState.db.setMeta("alert_seen_ssids", knownAlertSSIDs.sorted().joined(separator: "\n"))
        guard hadPriorSSID else { return }

        let hasTUN = appState.diagnostics.activeTunnels.contains(where: \.isProxyTunnel)
        let hasProxy = appState.diagnostics.detectedProxyModeLabel != nil
        let advice = hasTUN
            ? "虚拟网卡 TUN 已接管保护当前网络流量。"
            : (hasProxy ? "当前仅系统代理生效，建议确认开启 TUN 防止 UDP/直连泄露。" : "当前未检测到代理或 TUN 接管，请注意公共 Wi‑Fi 安全。")
        sendDebounced(
            categoryKey: "new_wifi_\(ssid)",
            title: "已连接新 Wi‑Fi：\(ssid)",
            body: advice,
            now: now
        )
    }

    private func evaluateNewHeavyProcess(appState: AppState, snap: CollectorLiveSnapshot, now: Date) {
        guard let history = appState.prior7DaysTrafficApps else { return }
        let candidates = snap.processRates.heavyTransfers
        guard !candidates.isEmpty else { return }
        let day = TimeBucket.startOfDay(now)
        if heavyAlertDay != day {
            notifiedHeavyNewProcs = TrafficAppHistory()
            heavyAlertDay = day
        }
        for item in candidates {
            guard !history.contains(item), !notifiedHeavyNewProcs.contains(item) else { continue }
            notifiedHeavyNewProcs.insert(process: item.process, bundleId: item.bundleId)
            sendDebounced(
                categoryKey: "new_proc_heavy_\(item.applicationKey)",
                title: "新应用产生大流量联网",
                body: "首次发现「\(item.displayName)」正在高速传输（上传 \(Fmt.menuRate(item.upRate)) / 下载 \(Fmt.menuRate(item.downRate))）。",
                now: now
            )
        }
    }

    private func evaluateNetworkRecovery(snap: CollectorLiveSnapshot, now: Date) {
        let isOffline = snap.activeLocation.locationId == "loc_offline"
            || snap.networkSummary.localIP == "—"
            || snap.networkSummary.networkTitle == "未连接"
        if isOffline {
            if offlineBeganAt == nil {
                offlineBeganAt = now
            }
            return
        }
        guard let began = offlineBeganAt else { return }
        offlineBeganAt = nil
        let outageSec = now.timeIntervalSince(began)
        guard outageSec >= 60 else { return }
        let mins = max(1, Int(outageSec / 60.0))
        let netName = snap.networkSummary.ssid.isEmpty ? snap.networkSummary.interfaceName : snap.networkSummary.ssid
        sendDebounced(
            categoryKey: "network_recovery",
            title: "网络已恢复连接",
            body: "断网约 \(mins) 分钟后已重新连上 \(netName)。",
            now: now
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
        if let submitNotification {
            submitNotification(identifier, title, body, completion)
            return
        }
        guard canUseUserNotifications else {
            completion?(false)
            return
        }
        let enqueue: @MainActor @Sendable (Bool) -> Void = { allowed in
            guard allowed else {
                completion?(false)
                return
            }
            NetworkActivityLogStore.shared.record(
                category: .notification,
                severity: .notice,
                title: title,
                detail: body
            )
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = .default
            let req = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
            UNUserNotificationCenter.current().add(req) { error in
                if let completion {
                    DispatchQueue.main.async { completion(error == nil) }
                }
            }
        }
        if completion == nil { enqueue(true) }
        else { checkNotificationAuthorization(enqueue) }
    }
}
