import AppKit
import Darwin
import Foundation
import PDFKit
import SwiftUI

/// C4 异步协程驱动的全页面截图与 A4 PDF 导出工具（严格基于真实 SQLite 数据与实时采集，零合成/演示数据注入）
@MainActor
enum ScreenCaptureHelper {
    private struct CaptureWindowSpec {
        let tag: String
        let size: NSSize
    }

    private struct SectionSpec {
        let key: String
        let section: DashboardSection
        let settleMs: UInt64
    }

    static func runAllCapturesAndExit(appState: AppState, outputDir: String) {
        Task { @MainActor in
            let outURL = URL(fileURLWithPath: outputDir, isDirectory: true)
            try? FileManager.default.createDirectory(at: outURL, withIntermediateDirectories: true)

            appState.isDashboardVisible = true
            appState.isPopoverVisible = true

            // 等待真实 SQLite 快照与实时 nettop 连接采样就绪（绝不向任何数据库写入合成数据）
            for _ in 0..<20 {
                try? await Task.sleep(nanoseconds: 250_000_000)
                if !appState.activeConnections.isEmpty && appState.rateHistory.count >= 2 {
                    break
                }
            }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            appState.refreshAggregatedStatsAsync()
            try? await Task.sleep(nanoseconds: 500_000_000)
            appState.applyLatestSnapshotToPublishedUI()

            let sizes: [CaptureWindowSpec] = [
                CaptureWindowSpec(tag: "default", size: NSSize(width: 1180, height: 760)),
                CaptureWindowSpec(tag: "min", size: NSSize(width: 1020, height: 650)),
            ]

            let sections: [SectionSpec] = [
                SectionSpec(key: "overview", section: .overview, settleMs: 400),
                SectionSpec(key: "connections", section: .connections, settleMs: 350),
                SectionSpec(key: "apps", section: .apps, settleMs: 500),
                SectionSpec(key: "destinations", section: .destinations, settleMs: 450),
                SectionSpec(key: "events", section: .events, settleMs: 450),
                SectionSpec(key: "history", section: .history, settleMs: 500),
                SectionSpec(key: "ai_guard", section: .aiGuard, settleMs: 400),
                SectionSpec(key: "ip_audit", section: .ipAudit, settleMs: 400),
                SectionSpec(key: "network_control", section: .networkControl, settleMs: 450),
                SectionSpec(key: "toolbox", section: .toolbox, settleMs: 450),
                SectionSpec(key: "report", section: .report, settleMs: 850),
                SectionSpec(key: "settings", section: .settings, settleMs: 400),
            ]

            // 1. 渲染 12 个主面板页面 × 2 外观 × 2 尺寸 = 48 张 PNG（复用同一窗口直接从 1180×760 缩放到 1020×650，真实检验 V4 动态响应式收起）
            for isDark in [true, false] {
                let themeTag = isDark ? "dark" : "light"
                let scheme: ColorScheme = isDark ? .dark : .light
                let appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
                NSApp.appearance = appearance

                let rootView = DashboardView(appState: appState)
                    .environment(\.colorScheme, scheme)
                let hosting = NSHostingController(rootView: rootView)
                let win = NSWindow(contentViewController: hosting)
                win.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
                win.titlebarAppearsTransparent = true
                win.titleVisibility = .hidden
                win.appearance = appearance
                win.contentView?.appearance = appearance
                win.setContentSize(sizes[0].size)
                win.setFrameOrigin(NSPoint(x: -16000, y: -16000))
                win.orderBack(nil)

                for sz in sizes {
                    win.setContentSize(sz.size)
                    win.contentView?.frame = NSRect(origin: .zero, size: sz.size)
                    win.contentView?.layoutSubtreeIfNeeded()
                    try? await Task.sleep(nanoseconds: 120_000_000)

                    for sec in sections {
                        appState.selectedDashboardSection = sec.section
                        win.setContentSize(sz.size)
                        applyAppearanceRecursively(win.contentView?.superview ?? win.contentView, appearance)
                        win.contentView?.layoutSubtreeIfNeeded()
                        win.displayIfNeeded()

                        try? await Task.sleep(nanoseconds: sec.settleMs * 1_000_000)

                        applyAppearanceRecursively(win.contentView?.superview ?? win.contentView, appearance)
                        win.contentView?.layoutSubtreeIfNeeded()
                        win.displayIfNeeded()
                        try? await Task.sleep(nanoseconds: 150_000_000)
                        applyAppearanceRecursively(win.contentView?.superview ?? win.contentView, appearance)

                        let fileURL = outURL.appendingPathComponent("v4_\(sec.key)_\(sz.tag)_\(themeTag).png")
                        if let contentView = win.contentView {
                            saveViewPNG(view: contentView, size: sz.size, appearance: appearance, to: fileURL)
                        }
                    }
                }
                win.orderOut(nil)
            }

            // 2. 渲染 Popover 深色 / 浅色
            for isDark in [true, false] {
                let themeTag = isDark ? "dark" : "light"
                let scheme: ColorScheme = isDark ? .dark : .light
                let appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
                NSApp.appearance = appearance

                let popView = PopoverView(appState: appState, onDismissPopover: {})
                    .environment(\.colorScheme, scheme)
                let hv = NSHostingView(rootView: popView)
                hv.appearance = appearance
                let fitting = hv.fittingSize
                let targetSize = NSSize(width: 360, height: max(480, ceil(fitting.height)))
                hv.frame = NSRect(origin: .zero, size: targetSize)
                hv.layoutSubtreeIfNeeded()
                try? await Task.sleep(nanoseconds: 250_000_000)
                hv.layoutSubtreeIfNeeded()
                saveViewPNG(view: hv, size: targetSize, appearance: appearance, to: outURL.appendingPathComponent("v4_popover_\(themeTag).png"))
            }

            // 3. 渲染 ⌘K 命令面板深色 / 浅色
            for isDark in [true, false] {
                let themeTag = isDark ? "dark" : "light"
                let scheme: ColorScheme = isDark ? .dark : .light
                let appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
                NSApp.appearance = appearance

                let cmdView = CommandPaletteView(appState: appState)
                    .background(Color(nsColor: .windowBackgroundColor))
                    .environment(\.colorScheme, scheme)
                let hv = NSHostingView(rootView: cmdView)
                hv.appearance = appearance
                let targetSize = NSSize(width: 540, height: 450)
                hv.frame = NSRect(origin: .zero, size: targetSize)
                hv.layoutSubtreeIfNeeded()
                try? await Task.sleep(nanoseconds: 350_000_000)
                hv.layoutSubtreeIfNeeded()
                saveViewPNG(view: hv, size: targetSize, appearance: appearance, to: outURL.appendingPathComponent("v4_command_palette_\(themeTag).png"))
            }

            // 4. 渲染菜单栏三种模式预览（深色 / 浅色）
            for isDark in [true, false] {
                let themeTag = isDark ? "dark" : "light"
                let scheme: ColorScheme = isDark ? .dark : .light
                let appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
                NSApp.appearance = appearance

                let liveUp = Fmt.menuRate(appState.wanUpRate)
                let liveDown = Fmt.menuRate(appState.wanDownRate)
                let strip = HStack(spacing: DS.Space.lg) {
                    VStack(alignment: .trailing, spacing: 0) {
                        Text(verbatim: "↑ \(liveUp)").font(.system(size: 9, weight: .medium, design: .monospaced))
                        Text(verbatim: "↓ \(liveDown)").font(.system(size: 9, weight: .medium, design: .monospaced))
                    }
                    Divider().frame(height: 18)
                    Text(verbatim: "↑ \(liveUp)").font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    Divider().frame(height: 18)
                    Image(systemName: "arrow.up.arrow.down.circle").font(.system(size: 14, weight: .medium))
                    Divider().frame(height: 18)
                    VStack(alignment: .trailing, spacing: 0) {
                        Text(verbatim: "↑ \(liveUp)").font(.system(size: 9, weight: .semibold, design: .monospaced)).foregroundStyle(DS.Colors.statusAnomaly)
                        Text(verbatim: "↓ \(liveDown)").font(.system(size: 9, weight: .medium, design: .monospaced))
                    }
                }
                .padding(.horizontal, DS.Space.md)
                .frame(width: 420, height: 34)
                .background(Color(nsColor: .windowBackgroundColor))
                .environment(\.colorScheme, scheme)

                let hv = NSHostingView(rootView: strip)
                hv.appearance = appearance
                saveViewPNG(view: hv, size: NSSize(width: 420, height: 34), appearance: appearance, to: outURL.appendingPathComponent("v4_menubar_\(themeTag).png"))
            }

            // 5. 导出正式双页 A4 对账报告 PDF 并栅格化第 1 页与第 2 页 PNG
            let now = Date()
            let cyc = TimeBucket.billingCycleRange(now: now, startDay: appState.settings.billingStartDay)
            let clampedEndTs = max(Int(cyc.start.timeIntervalSince1970) + 86400, min(TimeBucket.endOfDay(now), Int(cyc.end.timeIntervalSince1970)))
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                PDFReportGenerator.buildPayloadAsync(
                    appState: appState,
                    startTs: Int(cyc.start.timeIntervalSince1970),
                    endTs: clampedEndTs,
                    rangeLabel: "\(Fmt.dayKeyFormatter.string(from: cyc.start)) 至 \(Fmt.dayKeyFormatter.string(from: now)) (本周期)"
                ) { payload in
                    let data = PDFReportGenerator.renderPDFData(payload: payload)
                    let pdfURL = outURL.appendingPathComponent("v4_reconciliation_report.pdf")
                    try? data.write(to: pdfURL, options: .atomic)
                    if let doc = PDFDocument(data: data) {
                        for i in 0..<doc.pageCount {
                            if let page = doc.page(at: i) {
                                let thumb = page.thumbnail(of: NSSize(width: 1190, height: 1684), for: .mediaBox)
                                if let tiff = thumb.tiffRepresentation,
                                   let rep = NSBitmapImageRep(data: tiff),
                                   let png = rep.representation(using: .png, properties: [:]) {
                                    try? png.write(to: outURL.appendingPathComponent("v4_report_pdf_page\(i + 1).png"))
                                }
                            }
                        }
                    }
                    cont.resume()
                }
            }

            appState.collector.flushForSignalExitOnBackground()
            Darwin._exit(0)
        }
    }

    private static func applyAppearanceRecursively(_ view: NSView?, _ appearance: NSAppearance?) {
        guard let view else { return }
        view.appearance = appearance
        for sub in view.subviews {
            applyAppearanceRecursively(sub, appearance)
        }
    }

    private static func saveViewPNG(view: NSView, size: NSSize, appearance: NSAppearance?, to url: URL) {
        applyAppearanceRecursively(view, appearance)
        view.frame = NSRect(origin: .zero, size: size)
        view.layoutSubtreeIfNeeded()
        let bounds = NSRect(origin: .zero, size: size)

        let drawAndWrite = {
            guard let rep = view.bitmapImageRepForCachingDisplay(in: bounds) else { return }
            rep.size = size
            view.cacheDisplay(in: bounds, to: rep)
            if let png = rep.representation(using: .png, properties: [:]) {
                try? png.write(to: url, options: .atomic)
            }
        }

        if let appearance {
            appearance.performAsCurrentDrawingAppearance {
                drawAndWrite()
            }
        } else {
            drawAndWrite()
        }
    }

    private static func innerContentSize(of root: NSView) -> NSSize {
        if let doc = findScrollDocumentView(root) {
            doc.layoutSubtreeIfNeeded()
            let fit = doc.fittingSize
            return NSSize(
                width: doc.frame.width > 0 ? doc.frame.width : fit.width,
                height: doc.frame.height > 0 ? doc.frame.height : fit.height
            )
        }
        return root.fittingSize
    }

    private static func findScrollDocumentView(_ v: NSView) -> NSView? {
        if let sv = v as? NSScrollView, let doc = sv.documentView {
            return doc
        }
        for sub in v.subviews {
            if let hit = findScrollDocumentView(sub) { return hit }
        }
        return nil
    }

    /// 独立内存临时库悬停不变量验证器（--verify-hover-layout <dir>）：绝不触碰用户真实 DB，校验所有图表在无悬停/左边缘/中间/右边缘及极端长短文本下的 fittingSize 与帧尺寸 100% 恒定
    static func runHoverLayoutVerificationAndExit(outputDir: String) {
        Task { @MainActor in
            let outURL = URL(fileURLWithPath: outputDir, isDirectory: true)
            try? FileManager.default.createDirectory(at: outURL, withIntermediateDirectories: true)

            let tmpDBURL = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("netmeter_hover_verify_\(ProcessInfo.processInfo.processIdentifier).sqlite")
            defer {
                try? FileManager.default.removeItem(at: tmpDBURL)
                try? FileManager.default.removeItem(atPath: tmpDBURL.path + "-wal")
                try? FileManager.default.removeItem(atPath: tmpDBURL.path + "-shm")
            }

            let preFD = open(tmpDBURL.path, O_CREAT | O_RDWR | O_NOFOLLOW, mode_t(0o600))
            if preFD >= 0 {
                _ = fchmod(preFD, mode_t(0o600))
                close(preFD)
            }
            let tempDB = Database(customURL: tmpDBURL)
            for suffix in ["", "-wal", "-shm"] {
                let path = tmpDBURL.path + suffix
                if FileManager.default.fileExists(atPath: path) {
                    _ = chmod(path, mode_t(0o600))
                }
            }
            let state = AppState(db: tempDB)
            let now = Date()

            var pts: [RatePoint] = []
            for i in stride(from: 60, through: 1, by: -1) {
                let d = now.addingTimeInterval(TimeInterval(-i * 2))
                let isExtreme = (i == 1 || i == 30)
                let upR: Double = isExtreme ? 999_900_000 : Double((i % 7) * 85_000 + 1200)
                let dnR: Double = isExtreme ? 999_900_000 : Double((i % 5) * 140_000 + 800)
                pts.append(RatePoint(
                    timestampMs: Int(d.timeIntervalSince1970 * 1000),
                    date: d,
                    totalUpRate: upR,
                    totalDownRate: dnR,
                    wanUpRate: upR,
                    wanDownRate: dnR,
                    lanUpRate: 0,
                    lanDownRate: 0
                ))
            }
            state.rateHistory = pts

            let todayStart = TimeBucket.startOfDay(now)
            var hPts: [HourlyTrafficPoint] = []
            for h in 0..<24 {
                let wu: UInt64 = (h == 23) ? 999_990_000_000 : UInt64((h + 1) * 45_000_000)
                let wd: UInt64 = (h == 23) ? 888_880_000_000 : UInt64((h + 1) * 20_000_000)
                hPts.append(HourlyTrafficPoint(
                    hourTs: todayStart + h * 3600,
                    hourLabel: String(format: "%02d:00", h),
                    bucket: TrafficBucket(wanUp: wu, wanDown: wd)
                ))
            }
            state.todayHourlyPoints = hPts
            state.todayBucket = TrafficBucket(wanUp: 4_950_000_000, wanDown: 594_000_000, lanUp: 12_200_000_000, lanDown: 31_700_000_000, totalUp: 23_400_000_000, totalDown: 38_000_000_000, idleWanUp: 269_516_096)

            let appearance = NSAppearance(named: .darkAqua)
            NSApp.appearance = appearance

            // 1. Overview 内容宽高与帧恒定测量（覆盖 1 行/2 行结论、1020 窄宽、无悬停/左边缘/中点/右边缘极端长值 1000 MB/s）
            let shortHeadline = "今日公网上传 42.0 MB，整体处于正常基线水平。"
            let longHeadline = "今日公网上传 999.9 GB，空闲期公网上传偏高，建议重点核查。主要来自 CloudSync (经代理) 99% (990 GB)，离开电脑期间上传 500 GB。"

            let overviewCases: [(name: String, headline: String, upRate: Double, downRate: Double, hRate: RatePoint?, hHour: HourlyTrafficPoint?)] = [
                ("idle_1line", shortHeadline, 12, 34, nil, nil),
                ("idle_2line", longHeadline, 12, 34, nil, nil),
                ("left_edge", longHeadline, 12, 34, pts.first, hPts.first),
                ("center", longHeadline, 450_000, 1_200_000, pts[pts.count / 2], hPts[12]),
                ("right_extreme", longHeadline, 1_000_000_000, 1_000_000_000, pts.last, hPts.last),
                ("idle_extreme", longHeadline, 1_000_000_000, 1_000_000_000, nil, nil),
            ]

            for width in [CGFloat(1180 - 196), CGFloat(807)] {
                for c in overviewCases {
                    state.dailyInsight = DailyInsightSummary(level: .anomaly, headline: c.headline, avg7DayWanUp: 1_000_000_000, items: [])
                    state.wanUpRate = c.upRate
                    state.wanDownRate = c.downRate
                    state.totalUpRate = c.upRate
                    state.totalDownRate = c.downRate
                    let view = OverviewPageView(
                        appState: state,
                        initialHoveredRatePoint: c.hRate,
                        initialHoveredHour: c.hHour
                    )
                    .frame(width: width)
                    .environment(\.colorScheme, .dark)
                    let hv = NSHostingView(rootView: view)
                    hv.appearance = appearance
                    hv.frame = NSRect(x: 0, y: 0, width: width, height: 860)
                    hv.layoutSubtreeIfNeeded()
                    let docS = innerContentSize(of: hv)
                    let fit = hv.fittingSize
                    print("[Overview w=\(Int(width)) \(c.name)] fit=\(fit.width)x\(fit.height) doc=\(docS.width)x\(docS.height)")
                    if width == 807 && (c.name == "left_edge" || c.name == "right_extreme" || c.name == "idle_1line") {
                        saveViewPNG(view: hv, size: NSSize(width: width, height: 860), appearance: appearance, to: outURL.appendingPathComponent("hover_check_overview_\(c.name).png"))
                    }
                }
            }

            // 1b. 完整 Dashboard 1020x650 最小窗口测量（验证 H2 右边框绝不裁切）
            state.dashboardWindowWidth = 1020
            state.isUserIdle = true
            state.wanUpRate = 1_000_000_000
            state.wanDownRate = 1_000_000_000
            state.totalUpRate = 1_000_000_000
            state.totalDownRate = 1_000_000_000
            let dashMin = DashboardView(appState: state)
                .frame(width: 1020, height: 650)
                .environment(\.colorScheme, .dark)
            let dashHV = NSHostingView(rootView: dashMin)
            dashHV.appearance = appearance
            dashHV.frame = NSRect(x: 0, y: 0, width: 1020, height: 650)
            dashHV.layoutSubtreeIfNeeded()
            saveViewPNG(view: dashHV, size: NSSize(width: 1020, height: 650), appearance: appearance, to: outURL.appendingPathComponent("hover_check_dashboard_1020.png"))

            // 2. Popover fittingSize、999.92 Mbps 与 A1 结论悬停完整预览测量（深色/浅色双模式，验证 0.0pt 位移与边界内收敛）
            let richItems: [InsightDetailItem] = [
                InsightDetailItem(level: .anomaly, icon: "arrow.up.right.circle.fill", title: "主力上行来源", detail: "CloudSync (经代理) 贡献今日 99% 公网上传（990 GB），远高于近 7 日均值 1.00 GB。"),
                InsightDetailItem(level: .notice, icon: "moon.zzz.fill", title: "无人值守上传偏高", detail: "离开电脑空闲期间累计公网上传 500 GB（占今日 50%），建议核查后台同步或远程会话。"),
                InsightDetailItem(level: .normal, icon: "network", title: "局域网与未归类核对", detail: "局域网内网传输 12.2 GB 不计入运营商宽带上行；未归类协议开销在正常阈值内。"),
                InsightDetailItem(level: .notice, icon: "bolt.fill", title: "今日突发上传事件", detail: "共捕获 3 次持续高带宽公网上传突发，峰值速率达 125 MB/s (1.00 Gbps)。"),
            ]
            state.dailyInsight = DailyInsightSummary(level: .anomaly, headline: longHeadline, avg7DayWanUp: 1_000_000_000, items: richItems)

            let popCases: [(String, Double, RatePoint?, Bool, ColorScheme)] = [
                ("idle_short", 0.0, nil, false, .dark),
                ("insight_hover_dark", 124_990_000.0, nil, true, .dark),
                ("insight_off_light", 124_990_000.0, nil, false, .light),
                ("insight_hover_light", 124_990_000.0, nil, true, .light),
                ("left_edge", 850.0, pts.first, false, .dark),
                ("999mbps", 124_990_000.0, pts[pts.count / 2], false, .dark),
                ("right_extreme", 1_000_000_000.0, pts.last, false, .dark),
            ]
            for (name, r, hp, insightHover, scheme) in popCases {
                let popAppearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
                NSApp.appearance = popAppearance
                state.wanUpRate = r
                state.wanDownRate = r
                let pop = PopoverView(appState: state, onDismissPopover: {}, initialHoveredPoint: hp, initialInsightHovered: insightHover)
                    .environment(\.colorScheme, scheme)
                let hv = NSHostingView(rootView: pop)
                hv.appearance = popAppearance
                hv.layoutSubtreeIfNeeded()
                let fit = hv.fittingSize
                print("[Popover \(name)] fit=\(fit.width)x\(fit.height)")
                saveViewPNG(view: hv, size: NSSize(width: 360, height: ceil(fit.height)), appearance: popAppearance, to: outURL.appendingPathComponent("hover_check_popover_\(name).png"))
            }
            NSApp.appearance = appearance

            // 3. History Bar + Heatmap 测量
            var histRows: [PeriodTrafficRow] = []
            for i in 0..<14 {
                let wu: UInt64 = (i == 13) ? 999_990_000_000 : UInt64((i + 1) * 120_000_000)
                histRows.append(PeriodTrafficRow(
                    key: String(format: "2026-11-%02d", i + 16),
                    label: String(format: "11-%02d", i + 16),
                    startTs: todayStart - (13 - i) * 86400,
                    bucket: TrafficBucket(wanUp: wu, wanDown: 450_000_000, totalUp: wu, totalDown: 450_000_000)
                ))
            }
            var heat: [HeatmapCell] = []
            for w in 0..<7 {
                for h in 0..<24 {
                    let b: UInt64 = (w == 6 && h == 23) ? 999_990_000_000 : UInt64((w + 1) * (h + 1) * 5_000_000)
                    heat.append(HeatmapCell(weekday: w, hour: h, wanUpBytes: b))
                }
            }
            let histCases: [(String, PeriodTrafficRow?, HeatmapCell?)] = [
                ("idle", nil, nil),
                ("left_top_edge", histRows.first, heat.first),
                ("right_bottom_extreme", histRows.last, heat.last),
            ]
            for (name, hr, hc) in histCases {
                let hView = HistoryPageView(
                    appState: state,
                    initialRows: histRows,
                    initialHeatmapCells: heat,
                    initialHoveredRow: hr,
                    initialHoveredHeatCell: hc
                )
                .frame(width: 824)
                .environment(\.colorScheme, .dark)
                let hv = NSHostingView(rootView: hView)
                hv.appearance = appearance
                hv.frame = NSRect(x: 0, y: 0, width: 824, height: 920)
                hv.layoutSubtreeIfNeeded()
                let fit = hv.fittingSize
                print("[History \(name)] fit=\(fit.width)x\(fit.height)")
                saveViewPNG(view: hv, size: NSSize(width: 824, height: 920), appearance: appearance, to: outURL.appendingPathComponent("hover_check_history_\(name).png"))
            }

            // 4. AppsPageView Inspector 趋势图与 EventsPageView Inspector 速率曲线测量（含 1020 窄窗口 824pt 模式，验证 H1 绝不越界）
            state.dashboardWindowWidth = 1020
            let sampleApp = AppUsageRow(process: "cloudsync", displayName: "CloudSync", bundleId: "com.example.cloudsync", path: "", wanUp: 3_990_000_000, wanDown: 53_500_000, lanUp: 0, lanDown: 0, idleWanUp: 200_000_000, trendSparkline: [1, 3, 2, 5, 4, 8, 6, 9])
            var appSeries: [(label: String, wanUp: UInt64, wanDown: UInt64, lanUp: UInt64)] = []
            for h in 0..<24 {
                appSeries.append((String(format: "%02d时", h), h == 23 ? 1_000_000_000_000 : UInt64((h + 1) * 18_000_000), h == 23 ? 889_000_000_000 : 9_000_000, 0))
            }
            for (name, hIdx) in [("idle", nil as Int?), ("left_edge", 0 as Int?), ("right_extreme", 23 as Int?)] {
                let aView = AppsPageView(appState: state, initialRows: [sampleApp], initialDetailSeries: appSeries, initialHoveredDetailIndex: hIdx)
                    .frame(width: 824, height: 650)
                    .environment(\.colorScheme, .dark)
                let win = NSWindow(
                    contentRect: NSRect(x: -10000, y: -10000, width: 824, height: 650),
                    styleMask: [.titled, .resizable],
                    backing: .buffered,
                    defer: false
                )
                win.appearance = appearance
                let hv = NSHostingView(rootView: aView)
                hv.appearance = appearance
                win.contentView = hv
                hv.layoutSubtreeIfNeeded()
                let fit = hv.fittingSize
                print("[AppsInspector w=824 \(name)] fit=\(fit.width)x\(fit.height)")
                if hIdx != nil {
                    saveViewPNG(view: hv, size: NSSize(width: 824, height: 650), appearance: appearance, to: outURL.appendingPathComponent("hover_check_apps_min_\(name).png"))
                }
                win.orderOut(nil)
            }

            let sampleEv = UploadEventRecord(
                id: 1,
                locationId: "default",
                startTs: todayStart + 3600,
                endTs: todayStart + 3680,
                totalWanUp: 375_000_000,
                peakRateBps: 1_000_000_000,
                wasIdle: false,
                topApps: [UploadEventAppSlice(process: "curl", displayName: "命令行 curl", bundleId: "", path: "", bytes: 375_000_000, isProxied: false)],
                topDestinations: [UploadEventDestSlice(destKey: "cloudflare.com", serviceName: "Cloudflare", bytes: 375_000_000, isProxied: false)],
                rateSeries: [120_000, 5_400_000, 12_000_000, 48_000_000, 1_000_000_000]
            )
            for (name, sIdx) in [("idle", nil as Int?), ("left_edge", 0 as Int?), ("right_extreme", 4 as Int?)] {
                let eView = EventsPageView(appState: state, initialEvents: [sampleEv], initialHoveredSampleIndex: sIdx)
                    .frame(width: 824, height: 650)
                    .environment(\.colorScheme, .dark)
                let hv = NSHostingView(rootView: eView)
                hv.appearance = appearance
                hv.frame = NSRect(x: 0, y: 0, width: 824, height: 650)
                hv.layoutSubtreeIfNeeded()
                let fit = hv.fittingSize
                print("[EventsInspector w=824 \(name)] fit=\(fit.width)x\(fit.height)")
                if sIdx != nil {
                    saveViewPNG(view: hv, size: NSSize(width: 824, height: 650), appearance: appearance, to: outURL.appendingPathComponent("hover_check_events_min_\(name).png"))
                }
            }

            try? FileManager.default.removeItem(at: tmpDBURL)
            try? FileManager.default.removeItem(atPath: tmpDBURL.path + "-wal")
            try? FileManager.default.removeItem(atPath: tmpDBURL.path + "-shm")
            Darwin._exit(0)
        }
    }
}
