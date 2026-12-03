import Foundation

/// A1 本地规则洞察引擎（零联网，覆盖上下行双维 7 日对比、主要下载/上传 App、手机热点敏感守护、夜间/空闲静默流量、新增上传 App 与局域网分流说明）
enum InsightsEngine {
    static func evaluate(
        today: TrafficBucket,
        todayHourly: [HourlyTrafficPoint],
        topRealApps: [AppUsageRow],
        allTodayApps: [AppUsageRow],
        prior7DaysAvgWanUp: UInt64,
        prior7DaysAvgWanDown: UInt64 = 0,
        prior7DaysActiveDays: Int,
        prior7DaysKnownUploadApps: Set<String>,
        todayEventsCount: Int,
        isHotspotActive: Bool = false,
        sessionUpBytes: UInt64 = 0,
        sessionDownBytes: UInt64 = 0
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

        // 0. 手机热点上下行敏感守护（出门连热点时下载往往比上传更快耗尽流量包）
        let hotspotTotal = sessionUpBytes &+ sessionDownBytes
        if isHotspotActive && hotspotTotal >= 150_000_000 {
            let hotLvl: InsightLevel = hotspotTotal >= 1_000_000_000 ? .anomaly : .notice
            elevate(hotLvl)
            items.append(InsightDetailItem(
                level: hotLvl,
                icon: "personalhotspot",
                title: "正在使用手机热点 · 本次已消耗 \(Fmt.bytes(hotspotTotal))",
                detail: "本次热点连接已下载 \(Fmt.bytes(sessionDownBytes))、上传 \(Fmt.bytes(sessionUpBytes))，建议留意后台系统更新、视频预加载与云盘同步。"
            ))
        }

        // 1. 与过去 7 天上下行日均对比
        var baseRuleLevel: InsightLevel = .normal
        var levelWord = "上下行处于正常范围"
        if prior7DaysActiveDays > 0 && (prior7DaysAvgWanUp > 1_000_000 || prior7DaysAvgWanDown > 5_000_000) {
            let upRatio = prior7DaysAvgWanUp > 1_000_000 ? (Double(today.wanUp) / Double(prior7DaysAvgWanUp)) : 1.0
            let downRatio = prior7DaysAvgWanDown > 5_000_000 ? (Double(today.wanDown) / Double(prior7DaysAvgWanDown)) : 1.0

            if upRatio >= 3.0 && today.wanUp >= 500_000_000 {
                elevate(.anomaly)
                baseRuleLevel = .anomaly
                levelWord = String(format: "上传明显偏高（达近 7 日均值的 %.1f 倍）", upRatio)
                items.append(InsightDetailItem(
                    level: .anomaly,
                    icon: "chart.line.uptrend.xyaxis",
                    title: "上传显著高于近 7 日均值",
                    detail: "今日已上传 \(Fmt.bytes(today.wanUp))，达近 \(prior7DaysActiveDays) 日均值（\(Fmt.bytes(prior7DaysAvgWanUp))）的 \(String(format: "%.1f", upRatio)) 倍。"
                ))
            } else if upRatio >= 1.8 && today.wanUp >= 200_000_000 {
                elevate(.notice)
                baseRuleLevel = .notice
                levelWord = String(format: "上传高于日常水平（近 7 日均值的 %.1f 倍）", upRatio)
                items.append(InsightDetailItem(
                    level: .notice,
                    icon: "chart.bar.xaxis",
                    title: "上传高于近 7 日均值",
                    detail: "今日已上传 \(Fmt.bytes(today.wanUp))，近 \(prior7DaysActiveDays) 日均值为 \(Fmt.bytes(prior7DaysAvgWanUp))。"
                ))
            } else if downRatio >= 2.5 && today.wanDown >= 5_000_000_000 {
                elevate(.notice)
                baseRuleLevel = .notice
                levelWord = String(format: "大体积下载较活跃（近 7 日均值的 %.1f 倍）", downRatio)
                items.append(InsightDetailItem(
                    level: .notice,
                    icon: "arrow.down.circle.fill",
                    title: "今日下载量显著高于日常",
                    detail: "今日已下载 \(Fmt.bytes(today.wanDown))，为近 \(prior7DaysActiveDays) 日均值（\(Fmt.bytes(prior7DaysAvgWanDown))）的 \(String(format: "%.1f", downRatio)) 倍。"
                ))
            } else {
                let downAvgText = prior7DaysAvgWanDown > 0 ? "、下载 \(Fmt.bytes(prior7DaysAvgWanDown))" : ""
                items.append(InsightDetailItem(
                    level: .normal,
                    icon: "checkmark.circle",
                    title: "符合近 7 日日常水平",
                    detail: "近 \(prior7DaysActiveDays) 日日均上传 \(Fmt.bytes(prior7DaysAvgWanUp))\(downAvgText)，今日上下行流量平稳。"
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
            } else if today.wanDown >= 25_000_000_000 {
                elevate(.notice)
                baseRuleLevel = .notice
                levelWord = "单日大体积下载较活跃"
            }
            items.append(InsightDetailItem(
                level: .normal,
                icon: "calendar.badge.clock",
                title: "正在建立 7 日上下行基准",
                detail: "积累数日数据后，将自动对比近 7 日平均下载与上传水平。"
            ))
        }

        // 2A. 主要下载 App 及其占比（补齐下行洞察）
        var topDownPhrase = ""
        if let topDownApp = allTodayApps.max(by: { $0.wanDown < $1.wanDown }),
           topDownApp.wanDown >= 20_000_000,
           today.wanDown > 0 {
            let pct = min(100, Int(round(Double(topDownApp.wanDown) / Double(today.wanDown) * 100)))
            let proxyTag = topDownApp.isProxiedEstimate ? "（经代理）" : ""
            topDownPhrase = "下载主要由 \(topDownApp.displayName)\(proxyTag) 产生（\(Fmt.bytes(topDownApp.wanDown))，占 \(pct)%）。"
            items.append(InsightDetailItem(
                level: .normal,
                icon: "arrow.down.app.fill",
                title: "主要下载应用：\(topDownApp.displayName)\(proxyTag)",
                detail: "今日已下载 \(Fmt.bytes(topDownApp.wanDown))，占互联网总下载量的 \(pct)%。"
            ))
        }

        // 2B. 主要上传 App 及其占比
        var topUpPhrase = ""
        if let topApp = topRealApps.first, topApp.wanUp > 0, today.wanUp > 0 {
            let pct = min(100, Int(round(Double(topApp.wanUp) / Double(today.wanUp) * 100)))
            let proxyTag = topApp.isProxiedEstimate ? "（经代理）" : ""
            topUpPhrase = "上传主要由 \(topApp.displayName)\(proxyTag) 产生（\(Fmt.bytes(topApp.wanUp))，占 \(pct)%）。"
            items.append(InsightDetailItem(
                level: .normal,
                icon: "arrow.up.forward.app",
                title: "主要上传应用：\(topApp.displayName)\(proxyTag)",
                detail: "今日已上传 \(Fmt.bytes(topApp.wanUp))，占互联网总上传量的 \(pct)%。"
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

        // 4. 凌晨时段静默上传与静默大额下载（00:00 - 05:59）
        let nightHours = todayHourly.filter { (Int($0.hourLabel.prefix(2)) ?? 12) < 6 }
        let nightWanUp = nightHours.reduce(UInt64(0)) { $0 &+ $1.bucket.wanUp }
        let nightWanDown = nightHours.reduce(UInt64(0)) { $0 &+ $1.bucket.wanDown }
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
        if nightWanDown >= 1_000_000_000 {
            elevate(.notice)
            items.append(InsightDetailItem(
                level: .notice,
                icon: "icloud.and.arrow.down.fill",
                title: "凌晨时段静默大额下载",
                detail: "00:00–06:00 累计下载 \(Fmt.bytes(nightWanDown))，常见于 macOS 系统镜像预下载、游戏更新或本地模型权重拉取。"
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
                    && !prior7DaysKnownUploadApps.contains($0.process)
                    && !$0.memberProcesses.contains(where: { prior7DaysKnownUploadApps.contains($0) })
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
            lanPhrase = "另有 \(Fmt.bytes(totalLan)) 局域网内网传输已单独归类。"
            items.append(InsightDetailItem(
                level: .normal,
                icon: "wifi.router",
                title: "局域网内网传输已自动分离",
                detail: "今日内网传输共 \(Fmt.bytes(totalLan))（下载 \(Fmt.bytes(today.lanDown)) · 上传 \(Fmt.bytes(today.lanUp))），如 NAS 文件共享与隔空投送，不计入外网宽带。"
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

        let effectiveLevelWord: String
        switch overallLevel {
        case .normal:
            effectiveLevelWord = "上下行处于正常范围"
        case .notice:
            if isHotspotActive && hotspotTotal >= 150_000_000 {
                effectiveLevelWord = "当前处于手机热点，请留意消耗"
            } else if baseRuleLevel == .normal {
                effectiveLevelWord = "流量平稳，含后台静默活动"
            } else {
                effectiveLevelWord = levelWord
            }
        case .anomaly:
            if baseRuleLevel != .anomaly {
                if today.idleWanUp >= 500_000_000 {
                    effectiveLevelWord = "空闲时段上传偏高，建议核查"
                } else {
                    effectiveLevelWord = "流量波动明显偏高，建议核查"
                }
            } else {
                effectiveLevelWord = levelWord
            }
        }

        // 组装一句兼顾「下载 + 上传」的清晰总结
        let baseSentence = "今日互联网下载 \(Fmt.bytes(today.wanDown))、上传 \(Fmt.bytes(today.wanUp))，\(effectiveLevelWord)。"
        let dominantAppPhrase = Double(today.wanDown) >= Double(today.wanUp) * 2.0 && !topDownPhrase.isEmpty ? topDownPhrase : topUpPhrase
        let tailPart = !idlePhrase.isEmpty ? idlePhrase : lanPhrase
        let headline = [baseSentence, dominantAppPhrase, tailPart]
            .filter { !$0.isEmpty }
            .joined(separator: " ")

        return DailyInsightSummary(
            level: overallLevel,
            headline: headline,
            avg7DayWanUp: prior7DaysAvgWanUp,
            avg7DayWanDown: prior7DaysAvgWanDown,
            items: items
        )
    }
}
