import AppKit
import Charts
import CoreGraphics
import Foundation
import PDFKit
import SwiftUI

/// A6 正式对账报告数据载荷
struct ReconciliationReportPayload: Sendable {
    let rangeLabel: String
    let generatedAt: Date
    let deviceName: String
    let locationSummary: String
    let networkInterfaceSummary: String
    let totals: TrafficBucket
    let dailyRows: [PeriodTrafficRow]
    let top10UploadApps: [AppUsageRow]
    let events: [UploadEventRecord]
}

/// A6 A4 矢量多页 PDF 对账报告生成器（595.28 × 841.89 pt 标准 A4、页眉页脚、页码、品牌色、正式公文排版）
enum PDFReportGenerator {
    static let a4Width: CGFloat = 595.28
    static let a4Height: CGFloat = 841.89

    @MainActor
    static func buildPayloadAsync(
        appState: AppState,
        startTs: Int,
        endTs: Int,
        rangeLabel: String,
        flushFirst: Bool = false,
        completion: @escaping @MainActor @Sendable (ReconciliationReportPayload) -> Void
    ) {
        let locFilter = appState.locationFilter
        let overrides = appState.settings.appCategoryOverrides
        let deviceName = Host.current().localizedName ?? "Mac"
        let locName: String = {
            switch locFilter {
            case .ispCountedOnly:
                let names = appState.knownLocations.filter(\.includeInISP).map(\.name)
                return names.isEmpty ? "计入宽带对账的网络" : names.joined(separator: "、")
            case .allLocations:
                return "全部网络"
            case .single(let id):
                return appState.knownLocations.first(where: { $0.locationId == id })?.name ?? id
            }
        }()
        let netInfo = "\(appState.networkSummary.networkTitle) (\(appState.networkSummary.interfaceName) · \(appState.networkSummary.localIP))"

        let runQuery: @MainActor @Sendable () -> Void = {
            appState.db.runExportOnBackgroundQueue(work: { db in
                let totals = db.queryTotalsRaw(from: startTs, to: endTs, locationFilter: locFilter)
                let hourlyMap = db.queryHourlyTotalsRaw(from: startTs, to: endTs, locationFilter: locFilter)
                let rawProcs = db.queryAppUsageRaw(from: startTs, to: endTs, locationFilter: locFilter, categoryOverrides: overrides)
                let proxyAttrs = db.queryProxyAttributionRaw(from: startTs, to: endTs, locationFilter: locFilter)
                let events = db.queryUploadEventsRaw(from: startTs, to: endTs, locationFilter: locFilter)

                // 按天聚合柱状图序列
                let cal = Calendar.current
                var dayMap: [String: (ts: Int, b: TrafficBucket)] = [:]
                var orderedKeys: [String] = []
                var cur = Date(timeIntervalSince1970: TimeInterval(startTs))
                let endDate = Date(timeIntervalSince1970: TimeInterval(max(startTs, endTs - 1)))
                while cur <= endDate {
                    let k = Fmt.dayKeyFormatter.string(from: cur)
                    dayMap[k] = (TimeBucket.startOfDay(cur), TrafficBucket())
                    orderedKeys.append(k)
                    cur = cal.date(byAdding: .day, value: 1, to: cur) ?? endDate.addingTimeInterval(86400)
                }
                for (hTs, b) in hourlyMap {
                    let k = Fmt.dayKeyFormatter.string(from: Date(timeIntervalSince1970: TimeInterval(hTs)))
                    if var ex = dayMap[k] {
                        ex.b.add(b)
                        dayMap[k] = ex
                    }
                }
                let dailyRows = orderedKeys.compactMap { k -> PeriodTrafficRow? in
                    guard let e = dayMap[k] else { return nil }
                    return PeriodTrafficRow(key: k, label: String(k.dropFirst(5)), startTs: e.ts, bucket: e.b)
                }

                // 合并经代理真实应用 Top 10（不重复计入代理核心）
                var appDisplayMap: [String: AppUsageRow] = [:]
                for r in rawProcs where !ProxyDetector.isProxyCore(r.process) {
                    appDisplayMap[r.displayName] = r
                }
                var attrByProxy: [String: UInt64] = [:]
                for a in proxyAttrs {
                    attrByProxy[a.proxyProcess, default: 0] &+= a.estWanUp
                    guard a.appProcess != "__proxy_direct__", a.estWanUp > 0 else { continue }
                    if var ex = appDisplayMap[a.displayName] {
                        ex.wanUp &+= a.estWanUp
                        ex.wanDown &+= a.estWanDown
                        ex.idleWanUp &+= a.estIdleWanUp
                        ex.isProxiedEstimate = true
                        appDisplayMap[a.displayName] = ex
                    } else {
                        let cat = AppCategoryCatalog.classify(process: a.appProcess, displayName: a.displayName, bundleId: a.bundleId, overrides: overrides)
                        appDisplayMap[a.displayName] = AppUsageRow(
                            process: a.appProcess,
                            displayName: a.displayName,
                            bundleId: a.bundleId,
                            path: a.path,
                            category: cat,
                            wanUp: a.estWanUp,
                            wanDown: a.estWanDown,
                            lanUp: 0,
                            lanDown: 0,
                            idleWanUp: a.estIdleWanUp,
                            isProxiedEstimate: true
                        )
                    }
                }
                for r in rawProcs where ProxyDetector.isProxyCore(r.process) && r.wanUp > 0 {
                    let selfDirect = proxyAttrs.filter { $0.proxyProcess == r.process && $0.appProcess == "__proxy_direct__" }.reduce(UInt64(0)) { $0 &+ $1.estWanUp }
                    let clientAttr = (attrByProxy[r.process] ?? 0) > selfDirect ? ((attrByProxy[r.process] ?? 0) - selfDirect) : 0
                    let rem = r.wanUp > clientAttr ? (r.wanUp - clientAttr) : 0
                    if rem > 0 {
                        var copy = r
                        copy.wanUp = rem
                        if clientAttr > 0 { copy.displayName = "\(r.displayName)（代理自身）" }
                        appDisplayMap["proxy_res::\(r.process)"] = copy
                    }
                }
                let top10 = Array(appDisplayMap.values.filter { $0.wanUp > 0 }.sorted { $0.wanUp > $1.wanUp }.prefix(10))

                return ReconciliationReportPayload(
                    rangeLabel: rangeLabel,
                    generatedAt: Date(),
                    deviceName: deviceName,
                    locationSummary: locName,
                    networkInterfaceSummary: netInfo,
                    totals: totals,
                    dailyRows: dailyRows,
                    top10UploadApps: top10,
                    events: events
                )
            }, completion: { payload in
                completion(payload)
            })
        }

        if flushFirst {
            appState.collector.flushPendingAsync { runQuery() }
        } else {
            runQuery()
        }
    }

    /// 渲染正式双页 A4 矢量 PDF 二进制数据
    @MainActor
    static func renderPDFData(payload: ReconciliationReportPayload) -> Data {
        let pdfData = NSMutableData()
        var mediaBox = CGRect(x: 0, y: 0, width: a4Width, height: a4Height)

        guard let consumer = CGDataConsumer(data: pdfData as CFMutableData),
              let ctx = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else {
            return Data()
        }

        let totalPages = 2
        let page1 = ReportA4PageOneView(payload: payload, pageNumber: 1, totalPages: totalPages)
            .frame(width: a4Width, height: a4Height)
            .environment(\.colorScheme, .light)

        let page2 = ReportA4PageTwoView(payload: payload, pageNumber: 2, totalPages: totalPages)
            .frame(width: a4Width, height: a4Height)
            .environment(\.colorScheme, .light)

        for view in [AnyView(page1), AnyView(page2)] {
            let renderer = ImageRenderer(content: view)
            renderer.proposedSize = ProposedViewSize(width: a4Width, height: a4Height)
            ctx.beginPDFPage(nil)
            renderer.render { _, renderClosure in
                renderClosure(ctx)
            }
            ctx.endPDFPage()
        }

        ctx.closePDF()
        return pdfData as Data
    }
}

// MARK: - A4 Page 1: 封面页眉、元信息、核心汇总、每日公网柱状图、Top 10 上传 App

private struct ReportA4PageOneView: View {
    let payload: ReconciliationReportPayload
    let pageNumber: Int
    let totalPages: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            reportPageHeader(payload: payload)

            // 1. 对账元信息框
            HStack(spacing: 10) {
                metaField(label: "统计区间", value: payload.rangeLabel)
                    .frame(width: 185, alignment: .leading)
                metaField(label: "终端设备", value: payload.deviceName)
                metaField(label: "网络位置", value: payload.locationSummary)
                metaField(label: "接口与计量", value: "十进制 (1 GB = 10⁹ B)")
            }
            .padding(10)
            .background(Color.black.opacity(0.03), in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.black.opacity(0.08), lineWidth: 0.8))

            // 2. 四项核心指标卡片
            HStack(spacing: 10) {
                pdfKpiBox(title: "公网上传总计", value: Fmt.bytes(payload.totals.wanUp), sub: "\(Fmt.gbString(payload.totals.wanUp, digits: 3)) GB", tint: DS.Colors.upload)
                pdfKpiBox(title: "公网下载总计", value: Fmt.bytes(payload.totals.wanDown), sub: "\(Fmt.gbString(payload.totals.wanDown, digits: 3)) GB", tint: DS.Colors.download)
                pdfKpiBox(title: "空闲时段上传", value: Fmt.bytes(payload.totals.idleWanUp), sub: "锁屏或无操作期间", tint: DS.Colors.statusNotice)
                pdfKpiBox(title: "局域网传输", value: Fmt.bytes(payload.totals.lanUp &+ payload.totals.lanDown), sub: "仅限内网，不计入宽带", tint: DS.Colors.lan)
            }

            // 3. 每日公网上/下行柱状图
            VStack(alignment: .leading, spacing: 6) {
                sectionHeading(number: "01", title: "每日公网流量趋势")

                Chart {
                    ForEach(payload.dailyRows) { r in
                        BarMark(
                            x: .value("日期", r.label),
                            y: .value("字节", Double(r.bucket.wanUp))
                        )
                        .foregroundStyle(DS.Colors.upload)
                        .position(by: .value("方向", "公网上传"))
                        .cornerRadius(2)

                        BarMark(
                            x: .value("日期", r.label),
                            y: .value("字节", Double(r.bucket.wanDown))
                        )
                        .foregroundStyle(DS.Colors.download)
                        .position(by: .value("方向", "公网下载"))
                        .cornerRadius(2)
                    }
                }
                .chartYAxis {
                    AxisMarks(position: .leading, values: .automatic(desiredCount: 4)) { v in
                        AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5, dash: [3, 3]))
                            .foregroundStyle(Color.black.opacity(0.12))
                        AxisValueLabel {
                            if let d = v.as(Double.self) {
                                Text(verbatim: Fmt.bytes(d))
                                    .font(.system(size: 8.5, design: .monospaced))
                                    .foregroundStyle(.black.opacity(0.65))
                            }
                        }
                    }
                }
                .chartXAxis {
                    let visibleLabels = visibleXAxisLabelSet(for: payload.dailyRows)
                    AxisMarks { v in
                        if let s = v.as(String.self), visibleLabels.contains(s) {
                            AxisTick(stroke: StrokeStyle(lineWidth: 0.5))
                                .foregroundStyle(Color.black.opacity(0.22))
                            AxisValueLabel(centered: true) {
                                Text(verbatim: s)
                                    .font(.system(size: 8, design: .monospaced))
                                    .lineLimit(1)
                                    .fixedSize()
                                    .foregroundStyle(.black.opacity(0.65))
                            }
                        }
                    }
                }
                .frame(height: 155)
                .padding(10)
                .background(Color.white, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.black.opacity(0.10), lineWidth: 0.8))
            }

            // 4. Top 10 公网上传应用排行表
            VStack(alignment: .leading, spacing: 6) {
                sectionHeading(number: "02", title: "公网上传应用排行（Top 10）")

                VStack(spacing: 0) {
                    HStack(spacing: 6) {
                        Text("排名").frame(width: 26, alignment: .leading)
                        Text("应用名称").frame(maxWidth: .infinity, alignment: .leading)
                        Text("分类").frame(width: 68, alignment: .leading)
                        Text("传输通道").frame(width: 54, alignment: .leading)
                        Text("空闲时上传").frame(width: 62, alignment: .trailing)
                        Text("公网上传").frame(width: 66, alignment: .trailing)
                        Text("占比").frame(width: 40, alignment: .trailing)
                    }
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.black.opacity(0.7))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .background(Color.black.opacity(0.05))

                    if payload.top10UploadApps.isEmpty {
                        Text("所选区间内无公网上传应用记录")
                            .font(.system(size: 9.5))
                            .foregroundStyle(.black.opacity(0.5))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 18)
                    } else {
                        let denom = max(1, payload.totals.wanUp)
                        ForEach(Array(payload.top10UploadApps.enumerated()), id: \.offset) { idx, app in
                            let pct = min(100.0, Double(app.wanUp) / Double(denom) * 100.0)
                            HStack(spacing: 6) {
                                Text(verbatim: "#\(idx + 1)")
                                    .font(.system(size: 9, weight: .semibold, design: .monospaced))
                                    .frame(width: 26, alignment: .leading)
                                Text(verbatim: app.displayName)
                                    .font(.system(size: 9.2, weight: .medium))
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.82)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                Text(verbatim: app.category.rawValue)
                                    .font(.system(size: 8.5))
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.85)
                                    .foregroundStyle(.black.opacity(0.65))
                                    .frame(width: 68, alignment: .leading)
                                Text(verbatim: app.isProxiedEstimate ? "经代理估算" : "物理直连")
                                    .font(.system(size: 8.5))
                                    .lineLimit(1)
                                    .foregroundStyle(app.isProxiedEstimate ? DS.Colors.download : .black.opacity(0.65))
                                    .frame(width: 54, alignment: .leading)
                                Text(verbatim: Fmt.bytes(app.idleWanUp))
                                    .font(.system(size: 9, design: .monospaced))
                                    .foregroundStyle(.black.opacity(0.7))
                                    .frame(width: 62, alignment: .trailing)
                                Text(verbatim: Fmt.bytes(app.wanUp))
                                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(DS.Colors.uploadDeep)
                                    .frame(width: 66, alignment: .trailing)
                                Text(String(format: "%.1f%%", pct))
                                    .font(.system(size: 9, design: .monospaced))
                                    .foregroundStyle(.black.opacity(0.65))
                                    .frame(width: 40, alignment: .trailing)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5.5)
                            .background(idx % 2 == 1 ? Color.black.opacity(0.02) : Color.clear)
                        }
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 7))
                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color.black.opacity(0.10), lineWidth: 0.8))
            }

            Spacer(minLength: 0)
            reportPageFooter(pageNumber: pageNumber, totalPages: totalPages)
        }
        .padding(.horizontal, 34)
        .padding(.vertical, 28)
        .background(Color.white)
        .foregroundStyle(Color.black)
    }

    private func visibleXAxisLabelSet(for rows: [PeriodTrafficRow]) -> Set<String> {
        let count = rows.count
        guard count > 0 else { return [] }
        if count <= 8 {
            return Set(rows.map(\.label))
        }
        let step = max(2, Int(ceil(Double(count) / 6.0)))
        let startIdx = min(1, count - 1)
        let upper = max(startIdx + 1, count - 1)
        let indices = Array(stride(from: startIdx, to: upper, by: step))
        return Set(indices.map { rows[$0].label })
    }

    private func metaField(label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: label)
                .font(.system(size: 8.5, weight: .medium))
                .foregroundStyle(.black.opacity(0.55))
            Text(verbatim: value)
                .font(.system(size: 9.5, weight: .semibold))
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func pdfKpiBox(title: String, value: String, sub: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Circle().fill(tint).frame(width: 6, height: 6)
                Text(verbatim: title)
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.black.opacity(0.65))
            }
            Text(verbatim: value)
                .font(.system(size: 15, weight: .bold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(tint)
            Text(verbatim: sub)
                .font(.system(size: 8, design: .monospaced))
                .foregroundStyle(.black.opacity(0.55))
        }
        .padding(9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tint.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(tint.opacity(0.25), lineWidth: 0.8))
    }
}

// MARK: - A4 Page 2: 局域网与未归类核对、无人值守上传、上传突发事件表、SMB/ACK 统计口径声明

private struct ReportA4PageTwoView: View {
    let payload: ReconciliationReportPayload
    let pageNumber: Int
    let totalPages: Int

    var body: some View {
        let t = payload.totals
        let totalUpDenom = max(1, t.totalUp)

        VStack(alignment: .leading, spacing: 14) {
            reportPageHeader(payload: payload)

            // Section 03: 流量分类核对表
            VStack(alignment: .leading, spacing: 6) {
                sectionHeading(number: "03", title: "流量分类核对表")

                VStack(spacing: 0) {
                    HStack {
                        Text("统计分类").frame(width: 118, alignment: .leading)
                        Text("上传流量").frame(width: 78, alignment: .trailing)
                        Text("下载流量").frame(width: 78, alignment: .trailing)
                        Text("上传占比").frame(width: 52, alignment: .trailing)
                        Text("说明").frame(maxWidth: .infinity, alignment: .leading).padding(.leading, 10)
                    }
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.black.opacity(0.7))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .background(Color.black.opacity(0.05))

                    accountingRow(
                        name: "公网流量（运营商计费）",
                        up: t.wanUp,
                        down: t.wanDown,
                        pct: Double(t.wanUp) / Double(totalUpDenom) * 100,
                        note: "访问外部互联网的流量，经过宽带光猫并计入运营商账单",
                        tint: DS.Colors.uploadDeep
                    )
                    accountingRow(
                        name: "局域网流量",
                        up: t.lanUp,
                        down: t.lanDown,
                        pct: Double(t.lanUp) / Double(totalUpDenom) * 100,
                        note: "私有网段与本地链路传输（如文件共享、屏幕共享），不经过外网",
                        tint: DS.Colors.lan
                    )
                    accountingRow(
                        name: "系统与协议开销",
                        up: t.unclassifiedUp,
                        down: t.unclassifiedDown,
                        pct: Double(t.unclassifiedUp) / Double(totalUpDenom) * 100,
                        note: "含应用未运行期间的接口差额、局域网下载确认包及协议帧头开销",
                        tint: .black.opacity(0.65)
                    )
                    Divider()
                    accountingRow(
                        name: "网络接口总计 (en*)",
                        up: t.totalUp,
                        down: t.totalDown,
                        pct: 100.0,
                        note: "物理网卡实际收发总量（已排除 VPN 与本地回环虚拟接口，避免重复统计）",
                        tint: .black
                    )
                }
                .clipShape(RoundedRectangle(cornerRadius: 7))
                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color.black.opacity(0.10), lineWidth: 0.8))
            }

            // Section 04: 空闲时段上传记录
            VStack(alignment: .leading, spacing: 6) {
                sectionHeading(number: "04", title: "空闲时段公网上传记录")

                let idlePct = t.wanUp > 0 ? (Double(t.idleWanUp) / Double(t.wanUp) * 100.0) : 0
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: "区间内空闲时段公网上传合计：\(Fmt.bytes(t.idleWanUp))（占公网总上传 \(String(format: "%.1f%%", idlePct))）")
                            .font(.system(size: 10, weight: .semibold))
                        Text("判定标准：键鼠无操作超过设定时长（默认 5 分钟）或锁屏期间产生的公网上传流量。")
                            .font(.system(size: 8.5))
                            .foregroundStyle(.black.opacity(0.65))
                    }
                    Spacer()
                }
                .padding(9)
                .background(Color.black.opacity(0.025), in: RoundedRectangle(cornerRadius: 7))
                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color.black.opacity(0.08), lineWidth: 0.8))
            }

            // Section 05: 持续高上传事件列表
            VStack(alignment: .leading, spacing: 6) {
                sectionHeading(number: "05", title: "持续高上传事件（共 \(payload.events.count) 次，展示前 10 条）")

                VStack(spacing: 0) {
                    HStack(spacing: 6) {
                        Text("开始时间").frame(width: 82, alignment: .leading)
                        Text("持续时长").frame(width: 48, alignment: .leading)
                        Text("状态").frame(width: 44, alignment: .leading)
                        Text("主要应用与目的地").frame(maxWidth: .infinity, alignment: .leading)
                        Text("峰值速率").frame(width: 58, alignment: .trailing)
                        Text("累计上传").frame(width: 56, alignment: .trailing)
                    }
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.black.opacity(0.7))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .background(Color.black.opacity(0.05))

                    if payload.events.isEmpty {
                        Text("所选统计区间内未发生持续超阈值的公网上传突发事件。")
                            .font(.system(size: 9))
                            .foregroundStyle(.black.opacity(0.55))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 14)
                    } else {
                        ForEach(Array(payload.events.prefix(10).enumerated()), id: \.offset) { idx, ev in
                            let appStr = ev.topApps.first.map { $0.displayName + ($0.isProxied ? "(代理)" : "") } ?? "未知进程"
                            let destStr = ev.topDestinations.first?.destKey ?? ""
                            HStack(spacing: 6) {
                                Text(verbatim: Fmt.monthDayHMFormatter.string(from: ev.startDate))
                                    .font(.system(size: 8.5, design: .monospaced))
                                    .frame(width: 82, alignment: .leading)
                                Text(verbatim: Fmt.durationText(ev.durationSeconds))
                                    .font(.system(size: 8.5))
                                    .lineLimit(1)
                                    .frame(width: 48, alignment: .leading)
                                Text(verbatim: ev.wasIdle ? "无人值守" : "有人操作")
                                    .font(.system(size: 8.5, weight: .medium))
                                    .foregroundStyle(ev.wasIdle ? DS.Colors.uploadDeep : .black.opacity(0.65))
                                    .frame(width: 44, alignment: .leading)
                                Text(verbatim: destStr.isEmpty ? appStr : "\(appStr) → \(destStr)")
                                    .font(.system(size: 8.4))
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.80)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                Text(verbatim: Fmt.mbps(ev.peakRateBps))
                                    .font(.system(size: 8.5, design: .monospaced))
                                    .frame(width: 58, alignment: .trailing)
                                Text(verbatim: Fmt.bytes(ev.totalWanUp))
                                    .font(.system(size: 9, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(DS.Colors.uploadDeep)
                                    .frame(width: 56, alignment: .trailing)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(idx % 2 == 1 ? Color.black.opacity(0.02) : Color.clear)
                        }
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 7))
                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color.black.opacity(0.10), lineWidth: 0.8))
            }

            // Section 06: 统计口径说明
            VStack(alignment: .leading, spacing: 5) {
                sectionHeading(number: "06", title: "统计口径说明")

                VStack(alignment: .leading, spacing: 4) {
                    Text("1. 物理网卡与虚拟隧道去重：本报告仅对物理硬件接口（en* 以太网/Wi-Fi、pdp_ip*）采样，严格排除 lo0 回环及 utun*（Clash/VPN 虚拟网卡），杜绝代理软件流量被内核翻倍统计。")
                    Text("2. 为什么局域网 SMB/NAS 传输不算公网：目标 IP 命中 RFC1918 私网（10/8、172.16/12、192.168/16）、链路本地（169.254/16、fe80::/10）及同链路 IPv6 子网的数据帧仅在家庭路由器 LAN 交换芯片内转发，不经过宽带外网出口。")
                    Text("3. 为什么会产生「未归类上传」（TCP ACK 与 App 未运行期间补算）：(a) 从家庭 NAS 高速下载大文件时，TCP 协议必须回传约占下载量 2%~3% 的纯 ACK 确认帧（无应用层负载，100% 终结于内网对端）；(b) App 未运行或重启间隙由物理网卡硬件计数器续算的字节，因期间无逐连接快照亦归入「未归类」。")
                    Text("4. 若宽带账单上行远高于本报告「公网上传总计」，建议核查家庭局域网内其他联网设备（如 NAS、智能摄像头、电视盒子、手机云相册备份）的公网上行。")
                }
                .font(.system(size: 8.4))
                .foregroundStyle(.black.opacity(0.74))
                .lineSpacing(2)
                .padding(10)
                .background(DS.Colors.download.opacity(0.05), in: RoundedRectangle(cornerRadius: 7))
                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(DS.Colors.download.opacity(0.22), lineWidth: 0.8))
            }

            Spacer(minLength: 0)
            reportPageFooter(pageNumber: pageNumber, totalPages: totalPages)
        }
        .padding(.horizontal, 34)
        .padding(.vertical, 28)
        .background(Color.white)
        .foregroundStyle(Color.black)
    }

    private func accountingRow(name: String, up: UInt64, down: UInt64, pct: Double, note: String, tint: Color) -> some View {
        HStack {
            Text(verbatim: name)
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 118, alignment: .leading)
            Text(verbatim: Fmt.bytes(up))
                .font(.system(size: 9, weight: .medium, design: .monospaced))
                .frame(width: 78, alignment: .trailing)
            Text(verbatim: Fmt.bytes(down))
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(.black.opacity(0.7))
                .frame(width: 78, alignment: .trailing)
            Text(String(format: "%.1f%%", min(100, max(0, pct))))
                .font(.system(size: 8.5, design: .monospaced))
                .foregroundStyle(.black.opacity(0.65))
                .frame(width: 52, alignment: .trailing)
            Text(verbatim: note)
                .font(.system(size: 8.2))
                .foregroundStyle(.black.opacity(0.68))
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, 10)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5.5)
    }
}

@ViewBuilder
private func reportPageHeader(payload: ReconciliationReportPayload) -> some View {
    VStack(spacing: 8) {
        HStack(alignment: .center) {
            HStack(spacing: 8) {
                ZStack {
                    RoundedRectangle(cornerRadius: 6)
                        .fill(DS.Colors.brandNavyTop)
                        .frame(width: 26, height: 26)
                    HStack(spacing: 1) {
                        Image(systemName: "arrow.up").font(.system(size: 8.5, weight: .bold)).foregroundStyle(DS.Colors.upload)
                        Image(systemName: "arrow.down").font(.system(size: 8.5, weight: .bold)).foregroundStyle(DS.Colors.download)
                    }
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text("NetMeter 宽带流量对账报告")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(.black)
                    Text(verbatim: "本机网络流量核对报告 · \(payload.networkInterfaceSummary)")
                        .font(.system(size: 8.5))
                        .foregroundStyle(.black.opacity(0.55))
                }
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 1) {
                Text(verbatim: "生成时间：\(Fmt.fullDateTimeFormatter.string(from: payload.generatedAt))")
                    .font(.system(size: 8.5, design: .monospaced))
                    .foregroundStyle(.black.opacity(0.65))
                Text("标准 A4 · 十进制字节计量")
                    .font(.system(size: 8))
                    .foregroundStyle(DS.Colors.downloadDeep)
            }
        }
        Rectangle()
            .fill(LinearGradient(colors: [DS.Colors.upload, DS.Colors.download], startPoint: .leading, endPoint: .trailing))
            .frame(height: 2)
    }
}

@ViewBuilder
private func sectionHeading(number: String, title: String) -> some View {
    HStack(spacing: 6) {
        Text(verbatim: number)
            .font(.system(size: 9, weight: .bold, design: .monospaced))
            .foregroundStyle(.white)
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .background(DS.Colors.brandNavyTop, in: RoundedRectangle(cornerRadius: 4))
        Text(verbatim: title)
            .font(.system(size: 10.5, weight: .bold))
            .foregroundStyle(.black.opacity(0.88))
    }
}

@ViewBuilder
private func reportPageFooter(pageNumber: Int, totalPages: Int) -> some View {
    VStack(spacing: 5) {
        Rectangle().fill(Color.black.opacity(0.10)).frame(height: 0.75)
        HStack {
            Text("NetMeter — 数据仅存储于本机，保护隐私安全")
                .font(.system(size: 8))
                .foregroundStyle(.black.opacity(0.5))
            Spacer()
            Text(verbatim: "第 \(pageNumber) 页 / 共 \(totalPages) 页")
                .font(.system(size: 8.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(.black.opacity(0.65))
        }
    }
}
