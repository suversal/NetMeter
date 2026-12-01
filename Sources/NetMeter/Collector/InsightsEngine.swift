import Foundation

/// A1 本地规则洞察引擎（零联网，覆盖 7 日对比、头号上传 App、夜间上传、无人值守上传、新出现上传 App、局域网大流量）
enum InsightsEngine {
    static func evaluate(
        today: TrafficBucket,
        todayHourly: [HourlyTrafficPoint],
        topRealApps: [AppUsageRow],
        allTodayApps: [AppUsageRow],
        prior7DaysAvgWanUp: UInt64,
        prior7DaysActiveDays: Int,
        prior7DaysKnownUploadApps: Set<String>,
        todayEventsCount: Int
    ) -> DailyInsightSummary {
        var overallLevel: InsightLevel = .normal
        var items: [InsightDetailItem] = []

        func elevate(_ target: InsightLevel) {
            if target == .anomaly {
                overallLevel = .anomaly
            } else if target == .notice && overallLevel == .normal {
                overallLevel = .notice
            }
        }

        // 1. 与过去 7 天日均对比
        var baseRuleLevel: InsightLevel = .normal
        var levelWord = "处于正常范围"
        if prior7DaysActiveDays > 0 && prior7DaysAvgWanUp > 1_000_000 {
            let ratio = Double(today.wanUp) / Double(prior7DaysAvgWanUp)
            if ratio >= 3.0 && today.wanUp >= 500_000_000 {
                elevate(.anomaly)
                baseRuleLevel = .anomaly
                levelWord = String(format: "明显偏高（达近 7 日均值的 %.1f 倍）", ratio)
                items.append(InsightDetailItem(
                    level: .anomaly,
                    icon: "chart.line.uptrend.xyaxis",
                    title: "显著高于近 7 日均值",
                    detail: "今日已上传 \(Fmt.bytes(today.wanUp))，达近 \(prior7DaysActiveDays) 日均值（\(Fmt.bytes(prior7DaysAvgWanUp))）的 \(String(format: "%.1f", ratio)) 倍。"
                ))
            } else if ratio >= 1.8 && today.wanUp >= 200_000_000 {
                elevate(.notice)
                baseRuleLevel = .notice
                levelWord = String(format: "高于日常水平（近 7 日均值的 %.1f 倍）", ratio)
                items.append(InsightDetailItem(
                    level: .notice,
                    icon: "chart.bar.xaxis",
                    title: "高于近 7 日均值",
                    detail: "今日已上传 \(Fmt.bytes(today.wanUp))，近 \(prior7DaysActiveDays) 日均值为 \(Fmt.bytes(prior7DaysAvgWanUp))。"
                ))
            } else {
                items.append(InsightDetailItem(
                    level: .normal,
                    icon: "checkmark.circle",
                    title: "符合近 7 日日常水平",
                    detail: "近 \(prior7DaysActiveDays) 日平均上传 \(Fmt.bytes(prior7DaysAvgWanUp))，今日流量平稳。"
                ))
            }
        } else {
            if today.wanUp >= 10_000_000_000 {
                elevate(.anomaly)
                baseRuleLevel = .anomaly
                levelWord = "单日上传量较大，建议核查"
            } else if today.wanUp >= 3_000_000_000 {
                elevate(.notice)
                baseRuleLevel = .notice
                levelWord = "上传较活跃"
            }
            items.append(InsightDetailItem(
                level: .normal,
                icon: "calendar.badge.clock",
                title: "正在建立 7 日基准",
                detail: "积累数日数据后，将自动对比近 7 日平均上传水平。"
            ))
        }

        // 2. 主要上传 App 及其占比
        var topAppPhrase = ""
        if let topApp = topRealApps.first, topApp.wanUp > 0, today.wanUp > 0 {
            let pct = min(100, Int(round(Double(topApp.wanUp) / Double(today.wanUp) * 100)))
            let proxyTag = topApp.isProxiedEstimate ? "（经代理）" : ""
            topAppPhrase = "主要由 \(topApp.displayName)\(proxyTag) 产生（\(Fmt.bytes(topApp.wanUp))，占 \(pct)%）。"
            items.append(InsightDetailItem(
                level: .normal,
                icon: "arrow.up.forward.app",
                title: "主要上传应用：\(topApp.displayName)\(proxyTag)",
                detail: "已上传 \(Fmt.bytes(topApp.wanUp))，占今日公网上传的 \(pct)%。"
            ))
        }

        // 3. 空闲时段上传
        var idlePhrase = ""
        if today.idleWanUp >= 10_000_000 {
            let idleTop = allTodayApps.filter { !ProxyDetector.isProxyCore($0.process) }.max(by: { $0.idleWanUp < $1.idleWanUp })
            let lvl: InsightLevel = today.idleWanUp >= 500_000_000 ? .anomaly : (today.idleWanUp >= 100_000_000 ? .notice : .normal)
            elevate(lvl)
            if let idleTop, idleTop.idleWanUp > 0 {
                idlePhrase = "空闲时段 \(idleTop.displayName) 等上传了 \(Fmt.bytes(today.idleWanUp))。"
                items.append(InsightDetailItem(
                    level: lvl,
                    icon: "moon.zzz.fill",
                    title: "空闲时段存在后台上传",
                    detail: "电脑锁屏或空闲期间共上传 \(Fmt.bytes(today.idleWanUp))，其中 \(idleTop.displayName) 占 \(Fmt.bytes(idleTop.idleWanUp))。"
                ))
            } else {
                idlePhrase = "空闲时段后台上传了 \(Fmt.bytes(today.idleWanUp))。"
                items.append(InsightDetailItem(
                    level: lvl,
                    icon: "moon.zzz.fill",
                    title: "空闲时段存在后台上传",
                    detail: "电脑锁屏或空闲期间累计上传 \(Fmt.bytes(today.idleWanUp))。"
                ))
            }
        }

        // 4. 夜间上传（00:00 - 05:59）
        let nightWanUp = todayHourly
            .filter { (Int($0.hourLabel.prefix(2)) ?? 12) < 6 }
            .reduce(UInt64(0)) { $0 &+ $1.bucket.wanUp }
        if nightWanUp >= 200_000_000 {
            let nightLvl: InsightLevel = nightWanUp >= 10_000_000_000 ? .anomaly : .notice
            elevate(nightLvl)
            items.append(InsightDetailItem(
                level: nightLvl,
                icon: "sparkles",
                title: "凌晨时段活跃上传",
                detail: "00:00–06:00 累计上传 \(Fmt.bytes(nightWanUp))，可在「事件」中核对是否为定时备份。"
            ))
        }

        // 5. 新增上传应用（近 7 天未产生过公网上传）
        if !prior7DaysKnownUploadApps.isEmpty {
            let newUploaders = topRealApps.filter {
                $0.wanUp >= 5_000_000
                    && !ProxyDetector.isProxyCore($0.process)
                    && !$0.displayName.contains("未归因")
                    && !$0.displayName.contains("代理自身")
                    && !prior7DaysKnownUploadApps.contains($0.displayName)
            }
            if let firstNew = newUploaders.first {
                elevate(.notice)
                items.append(InsightDetailItem(
                    level: .notice,
                    icon: "plus.circle.fill",
                    title: "新增上传应用：\(firstNew.displayName)",
                    detail: "近 7 日无上传记录，今日已上传 \(Fmt.bytes(firstNew.wanUp))。"
                ))
            }
        }

        // 6. 局域网大流量排除提示
        var lanPhrase = ""
        let totalLan = today.lanUp &+ today.lanDown
        if totalLan >= 100_000_000 {
            lanPhrase = "另有 \(Fmt.bytes(totalLan)) 局域网传输不计入宽带。"
            items.append(InsightDetailItem(
                level: .normal,
                icon: "wifi.router",
                title: "局域网流量已自动排除",
                detail: "今日内网传输共 \(Fmt.bytes(totalLan))（上传 \(Fmt.bytes(today.lanUp))），如文件共享与屏幕共享，不计入宽带账单。"
            ))
        }

        if todayEventsCount >= 3 {
            elevate(.notice)
        }

        // 将异常与留意项排在前面
        let rankOrder: (InsightLevel) -> Int = { lvl in
            switch lvl {
            case .anomaly: return 0
            case .notice: return 1
            case .normal: return 2
            }
        }
        items.sort { rankOrder($0.level) < rankOrder($1.level) }

        // 确保首句语气与最终三级结论状态严格一致
        let effectiveLevelWord: String
        switch overallLevel {
        case .normal:
            effectiveLevelWord = "处于正常范围"
        case .notice:
            if baseRuleLevel == .normal {
                effectiveLevelWord = "流量平稳，含后台空闲上传"
            } else {
                effectiveLevelWord = levelWord
            }
        case .anomaly:
            if baseRuleLevel != .anomaly {
                if today.idleWanUp >= 500_000_000 {
                    effectiveLevelWord = "空闲时段上传偏高，建议核查"
                } else {
                    effectiveLevelWord = "上传量明显偏高，建议核查"
                }
            } else {
                effectiveLevelWord = levelWord
            }
        }

        // 组装一句人话总结
        let baseSentence = "今日公网上传 \(Fmt.bytes(today.wanUp))，\(effectiveLevelWord)。"
        let tailPart = !idlePhrase.isEmpty ? idlePhrase : lanPhrase
        let headline = [baseSentence, topAppPhrase, tailPart]
            .filter { !$0.isEmpty }
            .joined(separator: " ")

        return DailyInsightSummary(
            level: overallLevel,
            headline: headline,
            avg7DayWanUp: prior7DaysAvgWanUp,
            items: items
        )
    }
}
