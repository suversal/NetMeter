import Foundation
import UserNotifications

/// 流量告警与 A9 每日/每周摘要通知管理器（支持持续超速检测、配额 80%/100% 预警、每日 09:00 昨日摘要与每周一 09:00 周报）
@MainActor
final class AlertManager {
    private weak var appState: AppState?
    private var highUploadBeganAt: Date? = nil
    private var lastSentByCategory: [String: Date] = [:]
    private var lastDigestCheckAt: Date = .distantPast
    private var authRequested = false

    private let debounceInterval: TimeInterval = 30 * 60   // 30 分钟去抖

    init(appState: AppState) {
        self.appState = appState
        appState.onAlertCheckRequested = { [weak self] wanUpRate, today, cycle in
            self?.evaluate(wanUpRate: wanUpRate, today: today, cycle: cycle)
        }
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

        // A9 定时摘要检查（每 5 分钟检查一次是否已过早上 09:00）
        if (cfg.dailySummaryNotificationEnabled || cfg.weeklySummaryNotificationEnabled),
           now.timeIntervalSince(lastDigestCheckAt) >= 300 {
            lastDigestCheckAt = now
            requestAuthorizationIfNeeded()
            checkScheduledDigests(now: now, cfg: cfg)
        }

        guard cfg.alertsEnabled else {
            highUploadBeganAt = nil
            if appState.isUploadAlertActive { appState.isUploadAlertActive = false }
            return
        }

        requestAuthorizationIfNeeded()

        // 1. 公网上传速率超过 X Mbps 并持续 N 分钟
        let wanMbps = wanUpRate * 8.0 / 1_000_000.0
        if cfg.uploadAlertThresholdMbps > 0 && wanMbps >= cfg.uploadAlertThresholdMbps {
            let start = highUploadBeganAt ?? now
            highUploadBeganAt = start
            let requiredSec = Double(max(1, cfg.uploadAlertDurationMinutes)) * 60.0
            if now.timeIntervalSince(start) >= requiredSec {
                if !appState.isUploadAlertActive {
                    appState.isUploadAlertActive = true
                }
                sendDebounced(
                    categoryKey: "sustained_wan_upload",
                    title: "公网上传速率持续偏高",
                    body: String(
                        format: "公网上传已持续 %d 分钟超过 %.1f Mbps（当前 %.2f Mbps），请检查活跃上传应用。",
                        cfg.uploadAlertDurationMinutes,
                        cfg.uploadAlertThresholdMbps,
                        wanMbps
                    ),
                    now: now
                )
            }
        } else {
            highUploadBeganAt = nil
            if appState.isUploadAlertActive {
                appState.isUploadAlertActive = false
            }
        }

        // 2. 日/月配额 80%、100% 通知
        guard cfg.quotaAlertEnabled else { return }

        let todayKey = Fmt.dayKeyFormatter.string(from: now)
        let cycleRange = TimeBucket.billingCycleRange(now: now, startDay: cfg.billingStartDay)
        let cycleKey = Fmt.dayKeyFormatter.string(from: cycleRange.start)

        if let mUpGB = cfg.monthlyWanUploadQuotaGB, mUpGB > 0 {
            checkQuotaThreshold(
                usedBytes: cycle.wanUp,
                quotaGB: mUpGB,
                scopeName: "本计费周期公网上传",
                keyPrefix: "cycle_wan_up_\(cycleKey)",
                now: now
            )
        }

        if let mDownGB = cfg.monthlyWanDownloadQuotaGB, mDownGB > 0 {
            checkQuotaThreshold(
                usedBytes: cycle.wanDown,
                quotaGB: mDownGB,
                scopeName: "本计费周期公网下载",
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

    // MARK: - A9 每日早上 9 点昨日摘要 & 每周一早上 9 点周报推送

    private func checkScheduledDigests(now: Date, cfg: AppSettingsData) {
        guard let appState else { return }
        let cal = Calendar.current
        let hour = cal.component(.hour, from: now)
        guard hour >= 9 else { return }

        let todayKey = Fmt.dayKeyFormatter.string(from: now)
        let locFilter = appState.locationFilter
        let overrides = cfg.appCategoryOverrides

        if cfg.dailySummaryNotificationEnabled {
            appState.db.getMetaStringAsync("last_daily_digest_day") { [weak self] lastDay in
                guard let self, lastDay != todayKey, let appState = self.appState else { return }
                appState.db.setMetaStringAsync("last_daily_digest_day", todayKey)
                let todayStart = TimeBucket.startOfDay(now)
                let yStart = todayStart - 86400
                appState.db.runExportOnBackgroundQueue(work: { db -> (TrafficBucket, String, Int) in
                    let tot = db.queryTotalsRaw(from: yStart, to: todayStart, locationFilter: locFilter)
                    let apps = db.queryAppUsageRaw(from: yStart, to: todayStart, locationFilter: locFilter, categoryOverrides: overrides)
                    let evs = db.queryUploadEventsRaw(from: yStart, to: todayStart, locationFilter: locFilter)
                    let topName = apps.first?.displayName ?? "无公网上传应用"
                    return (tot, topName, evs.count)
                }, completion: { [weak self] res in
                    self?.deliverImmediateNotification(
                        identifier: "netmeter.daily.\(todayKey)",
                        title: "NetMeter 昨日流量摘要",
                        body: "昨日公网上传 \(Fmt.bytes(res.0.wanUp))（空闲期间 \(Fmt.bytes(res.0.idleWanUp))），头号来源：\(res.1)，突发上传事件 \(res.2) 次。"
                    )
                })
            }
        }

        let weekday = cal.component(.weekday, from: now) // 2 = Monday
        if cfg.weeklySummaryNotificationEnabled && weekday == 2 {
            appState.db.getMetaStringAsync("last_weekly_digest_day") { [weak self] lastWeekDay in
                guard let self, lastWeekDay != todayKey, let appState = self.appState else { return }
                appState.db.setMetaStringAsync("last_weekly_digest_day", todayKey)
                let todayStart = TimeBucket.startOfDay(now)
                let wStart = todayStart - 7 * 86400
                appState.db.runExportOnBackgroundQueue(work: { db -> (TrafficBucket, String, Int) in
                    let tot = db.queryTotalsRaw(from: wStart, to: todayStart, locationFilter: locFilter)
                    let apps = db.queryAppUsageRaw(from: wStart, to: todayStart, locationFilter: locFilter, categoryOverrides: overrides)
                    let evs = db.queryUploadEventsRaw(from: wStart, to: todayStart, locationFilter: locFilter)
                    let topName = apps.first?.displayName ?? "无公网上传应用"
                    return (tot, topName, evs.count)
                }, completion: { [weak self] res in
                    self?.deliverImmediateNotification(
                        identifier: "netmeter.weekly.\(todayKey)",
                        title: "NetMeter 上周流量周报",
                        body: "过去 7 天公网上传共 \(Fmt.bytes(res.0.wanUp))（下载 \(Fmt.bytes(res.0.wanDown))），头号应用：\(res.1)，共记录 \(res.2) 次上传突发。"
                    )
                })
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

        if ratio >= 1.0 {
            sendDebounced(
                categoryKey: "\(keyPrefix)_100",
                title: "\(scopeName)已达 100% 配额",
                body: "\(scopeName)已使用 \(Fmt.bytes(usedBytes))，达到设定配额 \(String(format: "%.1f GB", quotaGB))（\(String(format: "%.0f%%", ratio * 100))）。",
                now: now
            )
        } else if ratio >= 0.8 {
            sendDebounced(
                categoryKey: "\(keyPrefix)_80",
                title: "\(scopeName)已达 80% 配额预警",
                body: "\(scopeName)已使用 \(Fmt.bytes(usedBytes))（设定配额 \(String(format: "%.1f GB", quotaGB)) 的 \(String(format: "%.0f%%", ratio * 100))）。",
                now: now
            )
        }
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
        guard canUseUserNotifications else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default

        let req = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req, withCompletionHandler: nil)
    }
}
