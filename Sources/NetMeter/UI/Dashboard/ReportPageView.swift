import AppKit
import PDFKit
import SwiftUI

/// A6 对账报告页面：直接将双页 A4 矢量 PDF 渲染为高清纸张卡片预览（兼容深浅色与离屏截图，无 CATiledLayer 空白延迟），一键导出标准 PDF
struct ReportPageView: View {
    @ObservedObject var appState: AppState
    @Environment(\.colorScheme) private var colorScheme

    @State private var pdfData: Data = Data()
    @State private var pageImages: [NSImage] = []
    @State private var isGenerating: Bool = false
    @State private var generationSeq: Int = 0
    @State private var renderedFlushGen: Int = -1
    @State private var savedURL: URL? = nil
    @State private var exportErrorMessage: String? = nil

    private var activeRangeInfo: (startTs: Int, endTs: Int, label: String) {
        let now = Date()
        let cal = Calendar.current
        switch appState.sharedTimeRange {
        case .today:
            let k = Fmt.dayKeyFormatter.string(from: now)
            return (TimeBucket.startOfDay(now), TimeBucket.endOfDay(now), "\(k) (今日)")
        case .yesterday:
            let y = cal.date(byAdding: .day, value: -1, to: now) ?? now
            let k = Fmt.dayKeyFormatter.string(from: y)
            return (TimeBucket.startOfDay(y), TimeBucket.endOfDay(y), "\(k) (昨日)")
        case .last7Days:
            let s = cal.date(byAdding: .day, value: -6, to: cal.startOfDay(for: now)) ?? now
            return (TimeBucket.startOfDay(s), TimeBucket.endOfDay(now), "\(Fmt.dayKeyFormatter.string(from: s)) 至 \(Fmt.dayKeyFormatter.string(from: now)) (近7天)")
        case .last30Days:
            let s = cal.date(byAdding: .day, value: -29, to: cal.startOfDay(for: now)) ?? now
            return (TimeBucket.startOfDay(s), TimeBucket.endOfDay(now), "\(Fmt.dayKeyFormatter.string(from: s)) 至 \(Fmt.dayKeyFormatter.string(from: now)) (近30天)")
        case .billingCycle:
            let cyc = TimeBucket.billingCycleRange(now: now, startDay: appState.settings.billingStartDay)
            let clampedEndTs = max(Int(cyc.start.timeIntervalSince1970) + 86400, min(TimeBucket.endOfDay(now), Int(cyc.end.timeIntervalSince1970)))
            let endDisp = Date(timeIntervalSince1970: TimeInterval(clampedEndTs - 1))
            return (Int(cyc.start.timeIntervalSince1970), clampedEndTs, "\(Fmt.dayKeyFormatter.string(from: cyc.start)) 至 \(Fmt.dayKeyFormatter.string(from: endDisp)) (本周期)")
        case .custom:
            let s = min(appState.sharedCustomStart, appState.sharedCustomEnd)
            let e = max(appState.sharedCustomStart, appState.sharedCustomEnd)
            return (TimeBucket.startOfDay(s), TimeBucket.endOfDay(e), "\(Fmt.dayKeyFormatter.string(from: s)) 至 \(Fmt.dayKeyFormatter.string(from: e))")
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            controlHeader
            if appState.sharedTimeRange == .custom {
                Divider().opacity(0.5)
                customDateSubbar
            }
            if let err = exportErrorMessage {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(DS.Colors.statusAnomaly)
                    Text(verbatim: err)
                        .font(DS.Typography.secondary)
                        .foregroundStyle(DS.Colors.statusAnomaly)
                    Spacer()
                }
                .padding(.horizontal, DS.Space.md)
                .padding(.vertical, 6)
                .background(DS.Colors.statusAnomaly.opacity(0.10))
            }
            Divider()

            if isGenerating && pageImages.isEmpty {
                VStack(spacing: DS.Space.sm) {
                    ProgressView()
                    Text("正在生成 A4 流量统计报告…")
                        .font(DS.Typography.secondary)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if !pageImages.isEmpty {
                ScrollView {
                    VStack(spacing: DS.Space.lg) {
                        ForEach(Array(pageImages.enumerated()), id: \.offset) { idx, img in
                            VStack(spacing: DS.Space.xs) {
                                Image(nsImage: img)
                                    .resizable()
                                    .interpolation(.medium)
                                    .aspectRatio(595.28 / 841.89, contentMode: .fit)
                                    .frame(maxWidth: 640)
                                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                                            .strokeBorder(Color.primary.opacity(0.14), lineWidth: 1)
                                    )
                                    .shadow(
                                        color: Color.black.opacity(colorScheme == .dark ? 0.36 : 0.10),
                                        radius: 10,
                                        x: 0,
                                        y: 4
                                    )

                                Text(verbatim: "A4 第 \(idx + 1) 页 / 共 \(pageImages.count) 页")
                                    .font(DS.Typography.monoCaption)
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(DS.Space.lg)
                }
            } else {
                DSEmptyStateView(
                    symbol: "doc.richtext",
                    title: "准备生成流量报告",
                    message: "点击右上角「刷新预览」或「导出 PDF…」生成包含每日柱状图、Top 10 应用与口径声明的正式 A4 报告。",
                    actionTitle: "立即生成报告预览",
                    action: { regeneratePreview(flushFirst: false) }
                )
            }
        }
        .onAppear {
            regeneratePreview(flushFirst: false)
        }
        .onChange(of: appState.sharedTimeRange) { _, _ in
            regeneratePreview(flushFirst: false)
        }
        .onChange(of: appState.settings.selectedLocationFilterKey) { _, _ in regeneratePreview(flushFirst: false) }
        .onChange(of: appState.settings.maskPublicIPs) { _, _ in regeneratePreview(flushFirst: false) }
        .onChange(of: appState.settings.accentPalette) { _, _ in regeneratePreview(flushFirst: false) }
        .onChange(of: appState.settings.bandwidthUnit) { _, _ in regeneratePreview(flushFirst: false) }
        .onChange(of: appState.settings.billingStartDay) { _, _ in
            if appState.sharedTimeRange == .billingCycle {
                regeneratePreview(flushFirst: false)
            }
        }
        .onChange(of: appState.sharedCustomStart) { _, _ in if appState.sharedTimeRange == .custom { regeneratePreview(flushFirst: false) } }
        .onChange(of: appState.sharedCustomEnd) { _, _ in if appState.sharedTimeRange == .custom { regeneratePreview(flushFirst: false) } }
    }

    private var controlHeader: some View {
        HStack(spacing: DS.Space.sm) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: "网络流量统计报告预览 · \(activeRangeInfo.label)")
                    .font(DS.Typography.bodyMedium)
                    .lineLimit(1)
                Text("标准双页 A4 排版：包含每日流量趋势、Top 10 上传应用、流量分类汇总表与统计说明")
                    .font(DS.Typography.secondary)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            if let url = savedURL {
                Button("在访达中显示") {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .font(DS.Typography.secondary)
                .fixedSize()
                .dsPointingHand()
            }

            Button {
                regeneratePreview(flushFirst: true)
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11, weight: .semibold))
                    Text("刷新预览")
                        .font(.system(size: 11.5, weight: .medium))
                }
                .padding(.horizontal, 10)
                .frame(height: 28)
                .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous).strokeBorder(DS.Colors.cardBorder(colorScheme), lineWidth: 0.8))
            }
            .buttonStyle(.plain)
            .fixedSize()
            .dsPointingHand()

            Button {
                exportPDFWithSavePanel()
            } label: {
                HStack(spacing: 4.5) {
                    Image(systemName: "square.and.arrow.down.fill")
                        .font(.system(size: 11, weight: .semibold))
                    Text("导出 PDF 报告…")
                        .font(.system(size: 11.5, weight: .semibold))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 11)
                .frame(height: 28)
                .background(DS.Colors.downloadGradient, in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
            }
            .buttonStyle(.plain)
            .fixedSize()
            .disabled(pdfData.isEmpty || isGenerating)
            .dsPointingHand(!pdfData.isEmpty && !isGenerating)
        }
        .padding(.horizontal, DS.Space.md)
        .padding(.vertical, DS.Space.sm)
    }

    private var customDateSubbar: some View {
        let now = Date()
        let lowerEnd = min(appState.sharedCustomStart, now)
        return HStack(spacing: DS.Space.sm) {
            Image(systemName: "calendar.badge.clock")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            Text("自定义时段")
                .font(DS.Typography.secondaryMedium)
                .foregroundStyle(.secondary)
            DatePicker("从", selection: $appState.sharedCustomStart, in: ...appState.sharedCustomEnd, displayedComponents: .date)
                .datePickerStyle(.compact)
                .font(DS.Typography.secondary)
                .fixedSize()
            DatePicker("至", selection: $appState.sharedCustomEnd, in: lowerEnd...now, displayedComponents: .date)
                .datePickerStyle(.compact)
                .font(DS.Typography.secondary)
                .fixedSize()
            Spacer()
        }
        .padding(.horizontal, DS.Space.md)
        .frame(height: 34)
        .background(DS.Colors.subtleFill(colorScheme).opacity(0.5))
    }

    private static func renderThumbnails(from rendered: Data) -> [NSImage] {
        autoreleasepool {
            var list: [NSImage] = []
            if let doc = PDFDocument(data: rendered) {
                for i in 0..<doc.pageCount {
                    if let p = doc.page(at: i) {
                        list.append(p.thumbnail(of: NSSize(width: 840, height: 1188), for: .mediaBox))
                    }
                }
            }
            return list
        }
    }

    private func regeneratePreview(flushFirst: Bool) {
        generationSeq &+= 1
        let reqSeq = generationSeq
        isGenerating = true
        exportErrorMessage = nil
        let info = activeRangeInfo
        PDFReportGenerator.buildPayloadAsync(
            appState: appState,
            startTs: info.startTs,
            endTs: info.endTs,
            rangeLabel: info.label,
            flushFirst: flushFirst
        ) { payload in
            guard reqSeq == generationSeq else { return }
            let capturedGen = appState.dbFlushGeneration
            let rendered = PDFReportGenerator.renderPDFData(payload: payload)
            DispatchQueue.global(qos: .userInitiated).async {
                let thumbs = Self.renderThumbnails(from: rendered)
                DispatchQueue.main.async {
                    guard reqSeq == generationSeq else { return }
                    pdfData = rendered
                    pageImages = thumbs
                    renderedFlushGen = capturedGen
                    isGenerating = false
                }
            }
        }
    }

    private func exportPDFWithSavePanel() {
        guard !pdfData.isEmpty, !isGenerating else { return }
        let tsFmt = DateFormatter()
        tsFmt.dateFormat = "yyyyMMdd-HHmmss"
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.allowedContentTypes = [.pdf]
        panel.title = "导出 NetMeter 流量报告 PDF"
        panel.nameFieldStringValue = "NetMeter-流量统计报告-\(tsFmt.string(from: Date())).pdf"
        guard panel.runModal() == .OK, let url = panel.url else { return }

        if appState.dbFlushGeneration != renderedFlushGen {
            generationSeq &+= 1
            let reqSeq = generationSeq
            isGenerating = true
            let info = activeRangeInfo
            PDFReportGenerator.buildPayloadAsync(
                appState: appState,
                startTs: info.startTs,
                endTs: info.endTs,
                rangeLabel: info.label,
                flushFirst: true
            ) { payload in
                let freshRendered = PDFReportGenerator.renderPDFData(payload: payload)
                let capturedGen = appState.dbFlushGeneration
                do {
                    try freshRendered.write(to: url, options: .atomic)
                    savedURL = url
                    exportErrorMessage = nil
                    appState.showDashboardToast("已导出最新 PDF 流量报告")
                } catch {
                    savedURL = nil
                    exportErrorMessage = "导出 PDF 失败：\(error.localizedDescription)"
                }
                DispatchQueue.global(qos: .userInitiated).async {
                    let thumbs = Self.renderThumbnails(from: freshRendered)
                    DispatchQueue.main.async {
                        guard reqSeq == generationSeq else { return }
                        pdfData = freshRendered
                        pageImages = thumbs
                        renderedFlushGen = capturedGen
                        isGenerating = false
                    }
                }
            }
        } else {
            do {
                try pdfData.write(to: url, options: .atomic)
                savedURL = url
                exportErrorMessage = nil
                appState.showDashboardToast("已导出 PDF 流量报告")
            } catch {
                savedURL = nil
                exportErrorMessage = "导出 PDF 失败：\(error.localizedDescription)"
            }
        }
    }
}
