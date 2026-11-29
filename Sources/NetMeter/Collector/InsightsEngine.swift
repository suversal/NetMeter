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
        var levelWord = "属正常水平"
        if prior7DaysActiveDays > 0 && prior7DaysAvgWanUp > 1_000_000 {
            let ratio = Double(today.wanUp) / Double(prior7DaysAvgWanUp)
            if ratio >= 3.0 && today.wanUp >= 500_000_000 {
                elevate(.anomaly)
                levelWord = String(format: "明显偏高（达近7日均值的 %.1f 倍）", ratio)
                items.append(InsightDetailItem(
                    level: .anomaly,
                    icon: "chart.line.uptrend.xyaxis",
                    title: "较近 7 日均值显著激增",
                    detail: "今日公网上传 \(Fmt.bytes(today.wanUp))，为过去 \(prior7DaysActiveDays) 天日均（\(Fmt.bytes(prior7DaysAvgWanUp))）的 \(String(format: "%.1f", ratio)) 倍。"
                ))
            } else if ratio >= 1.8 && today.wanUp >= 200_000_000 {
                elevate(.notice)
                levelWord = String(format: "略高于常态（近7日均值的 %.1f 倍）", ratio)
                items.append(InsightDetailItem(
                    level: .notice,
                    icon: "chart.bar.xaxis",
                    title: "高于近 7 日均值",
                    detail: "今日公网上传 \(Fmt.bytes(today.wanUp))，过去 \(prior7DaysActiveDays) 天日均为 \(Fmt.bytes(prior7DaysAvgWanUp))。"
                ))
            } else {
                items.append(InsightDetailItem(
                    level: .normal,
                    icon: "checkmark.circle",
                    title: "与近 7 日均值对比正常",
                    detail: "过去 \(prior7DaysActiveDays) 天日均公网上传 \(Fmt.bytes(prior7DaysAvgWanUp))，今日无异常激增。"
                ))
            }
        } else {
            if today.wanUp >= 10_000_000_000 {
                elevate(.anomaly)
                levelWord = "单日公网上传量较大，建议核查"
            } else if today.wanUp >= 3_000_000_000 {
                elevate(.notice)
                levelWord = "公网上传较活跃，建议留意"
            }
            items.append(InsightDetailItem(
                level: .normal,
                icon: "calendar.badge.clock",
                title: "7 日基线积累中",
                detail: "累积满多日历史后将自动对比过去 7 天的日均公网上行水平。"
            ))
        }

        // 2. 头号上传 App 及其占比
        var topAppPhrase = ""
        if let topApp = topRealApps.first, topApp.wanUp > 0, today.wanUp > 0 {
            let pct = min(100, Int(round(Double(topApp.wanUp) / Double(today.wanUp) * 100)))
            let proxyTag = topApp.isProxiedEstimate ? "（经代理）" : ""
            topAppPhrase = "主要来自 \(topApp.displayName)\(proxyTag) \(pct)%（\(Fmt.bytes(topApp.wanUp))）。"
            items.append(InsightDetailItem(
                level: .normal,
                icon: "arrow.up.forward.app",
                title: "头号上传来源：\(topApp.displayName)\(proxyTag)",
                detail: "贡献 \(Fmt.bytes(topApp.wanUp))，占今日公网总上传的 \(pct)%。"
            ))
        }

        // 3. 无人值守（离开电脑期间）上传
        var idlePhrase = ""
        if today.idleWanUp >= 10_000_000 {
            let idleTop = allTodayApps.filter { !ProxyDetector.isProxyCore($0.process) }.max(by: { $0.idleWanUp < $1.idleWanUp })
            let lvl: InsightLevel = today.idleWanUp >= 500_000_000 ? .anomaly : (today.idleWanUp >= 100_000_000 ? .notice : .normal)
            elevate(lvl)
            if let idleTop, idleTop.idleWanUp > 0 {
                idlePhrase = "离开电脑期间 \(idleTop.displayName) 等上传了 \(Fmt.bytes(today.idleWanUp))。"
                items.append(InsightDetailItem(
                    level: lvl,
                    icon: "moon.zzz.fill",
                    title: "无人操作期间产生公网上传",
                    detail: "你离开电脑期间共上传 \(Fmt.bytes(today.idleWanUp))，其中 \(idleTop.displayName) 上传 \(Fmt.bytes(idleTop.idleWanUp))。"
                ))
            } else {
                idlePhrase = "离开电脑期间产生 \(Fmt.bytes(today.idleWanUp)) 公网上传。"
                items.append(InsightDetailItem(
                    level: lvl,
                    icon: "moon.zzz.fill",
                    title: "无人操作期间产生公网上传",
                    detail: "空闲/锁屏期间累计公网上传 \(Fmt.bytes(today.idleWanUp))。"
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
                title: "凌晨时段（00:00–06:00）活跃上传",
                detail: "凌晨时段累计公网上传 \(Fmt.bytes(nightWanUp))，可结合「事件」页确认是否为正常夜间工作或定时备份。"
            ))
        }

        // 5. 新出现的上传 App（过去 7 天从未产生过公网上传）
        if !prior7DaysKnownUploadApps.isEmpty {
            let newUploaders = topRealApps.filter {
                $0.wanUp >= 5_000_000
                    && !ProxyDetector.isProxyCore($0.process)
                    && !$0.displayName.contains("未归因")
                    && !prior7DaysKnownUploadApps.contains($0.displayName)
            }
            if let firstNew = newUploaders.first {
                elevate(.notice)
                items.append(InsightDetailItem(
                    level: .notice,
                    icon: "plus.circle.fill",
                    title: "新出现的上传应用：\(firstNew.displayName)",
                    detail: "该应用在过去 7 天无上传记录，今日新增公网上传 \(Fmt.bytes(firstNew.wanUp))。"
                ))
            }
        }

        // 6. 局域网大流量隔离提示
        var lanPhrase = ""
        let totalLan = today.lanUp &+ today.lanDown
        if totalLan >= 100_000_000 {
            lanPhrase = "局域网内网传输 \(Fmt.bytes(totalLan)) 不经过运营商。"
            items.append(InsightDetailItem(
                level: .normal,
                icon: "wifi.router",
                title: "局域网大流量已自动剥离",
                detail: "今日局域网（如 SMB 文件共享/屏幕共享）共传输 \(Fmt.bytes(totalLan))（其中上传 \(Fmt.bytes(today.lanUp))），完全在内网交换机流转，不计入运营商外网账单。"
            ))
        }

        if todayEventsCount >= 3 {
            elevate(.notice)
        }

        // 将异常与留意项排在前面，确保概览卡片前 3 行即可直接看到触发升级的原因
        let rankOrder: (InsightLevel) -> Int = { lvl in
            switch lvl {
            case .anomaly: return 0
            case .notice: return 1
            case .normal: return 2
            }
        }
        items.sort { rankOrder($0.level) < rankOrder($1.level) }

        // 确保首句语气与最终三级结论状态严格一致，杜绝徽标显示「留意/异常」而正文仍写「属正常水平」或徽标显示「异常」而正文写「建议留意」
        let effectiveLevelWord: String
        switch overallLevel {
        case .normal:
            effectiveLevelWord = "属正常水平"
        case .notice:
            if levelWord.contains("正常") {
                effectiveLevelWord = "整体平稳（含凌晨或空闲期上传，建议留意）"
            } else {
                effectiveLevelWord = levelWord
            }
        case .anomaly:
            if levelWord.contains("正常") || levelWord.contains("留意") || levelWord.contains("略高于") {
                if today.idleWanUp >= 500_000_000 {
                    effectiveLevelWord = "空闲期公网上传偏高，建议重点核查"
                } else {
                    effectiveLevelWord = "上行量明显偏高，建议重点核查"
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
