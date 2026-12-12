import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - 1. 增强纯净度档案卡（双 ISP 鉴别 + 五段式风险光谱刻度条 + 5 源国内外地理比对）

struct IPPurityEnhancedDossierPanel: View {
    let dossier: IPPurityEnhancedDossier
    let isChecking: Bool
    let maskPublicIPs: Bool
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // 顶部：双 ISP 三态徽章 + 风险评级 + 纯净/风控比
            HStack(spacing: 8) {
                Image(systemName: "waveform.badge.magnifyingglass")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(DS.Glass.Accent.blue)
                Text("双 ISP 鉴别 · 风险光谱 · 5 源定位比对")
                    .font(.system(size: 11.5, weight: .semibold))

                if isChecking {
                    ProgressView().controlSize(.mini)
                }

                Spacer(minLength: 4)

                if dossier.isLoaded {
                    DSStatusBadge(level: dossier.dualISPClass.level, customText: dossier.dualISPClass.rawValue)

                    if let isNative = dossier.isNativeIP {
                        DSStatusBadge(
                            level: isNative ? .normal : .notice,
                            customText: isNative ? "原生 IP" : "广播 IP"
                        )
                    }

                    if dossier.isVPNOrProxy {
                        DSStatusBadge(level: .anomaly, customText: "VPN / Proxy")
                    }
                    if dossier.isTor {
                        DSStatusBadge(level: .anomaly, customText: "Tor")
                    }
                }
            }

            if !dossier.isLoaded && !isChecking {
                Text("点击上方「一键全面体检」或「重测纯净度」，即可执行双 ISP 住宅鉴别、0–100% 风险光谱评估与国内外 5 源地理位置防送中比对。")
                    .font(DS.Typography.secondary)
                    .foregroundStyle(.secondary)
            } else if dossier.isLoaded {
                // 五段式风险光谱刻度条（0 - 15 - 30 - 55 - 75 - 100）
                riskSpectrumGauge(score: dossier.riskScore, grade: dossier.riskGrade, level: dossier.riskLevel)

                // 纯净 / 风控比双色条 + ASN/Company 类型说明
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(String(format: "纯净度 %.0f%%", dossier.cleanPercent))
                            .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(DS.Glass.Accent.emerald)
                        Spacer()
                        if !dossier.asnType.isEmpty || !dossier.companyType.isEmpty {
                            Text(verbatim: "ASN: \(dossier.asnType.isEmpty ? "—" : dossier.asnType.uppercased()) · 组织: \(dossier.companyType.isEmpty ? "—" : dossier.companyType.uppercased())")
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text(String(format: "风控值 %.0f%%", dossier.riskPercent))
                            .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(dossier.riskLevel.color)
                    }

                    GeometryReader { geo in
                        let w = max(20, geo.size.width)
                        let cleanW = w * CGFloat(min(100, max(0, dossier.cleanPercent)) / 100.0)
                        HStack(spacing: 1.5) {
                            Capsule()
                                .fill(DS.Glass.Accent.emerald.opacity(0.85))
                                .frame(width: max(3, cleanW))
                            Capsule()
                                .fill(DS.Glass.Accent.coral.opacity(0.85))
                                .frame(maxWidth: .infinity)
                        }
                    }
                    .frame(height: 5)
                }

                // 5 源国内外地理位置交叉比对表
                if !dossier.geoRows.isEmpty {
                    Divider().opacity(0.45)

                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            Text("国内外 5 源地理位置交叉比对")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.secondary)
                            Spacer()
                            DSStatusBadge(
                                level: dossier.isSuspectedCNDrift ? .anomaly : (dossier.hasCountryDrift ? .notice : .normal),
                                customText: dossier.isSuspectedCNDrift
                                    ? "疑似送中 / 定位漂移"
                                    : (dossier.hasCountryDrift ? "多源国家不一致" : "多源定位一致")
                            )
                        }

                        LazyVGrid(
                            columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)],
                            spacing: 6
                        ) {
                            ForEach(dossier.geoRows) { row in
                                HStack(spacing: 6) {
                                    Text(verbatim: row.sourceName)
                                        .font(.system(size: 10, weight: .medium))
                                        .foregroundStyle(row.isDomesticSource ? DS.Glass.Accent.amber : .secondary)
                                        .frame(width: 82, alignment: .leading)
                                        .lineLimit(1)

                                    Text(verbatim: row.flagEmoji)
                                        .font(.system(size: 12))

                                    Text(verbatim: row.locationText)
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundStyle(.primary.opacity(0.92))
                                        .lineLimit(1)
                                        .truncationMode(.tail)

                                    Spacer(minLength: 0)
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .background(
                                    RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
                                        .fill(Color.primary.opacity(colorScheme == .dark ? 0.045 : 0.035))
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
                                        .strokeBorder(DS.Colors.cardBorder(colorScheme), lineWidth: 0.6)
                                )
                            }
                        }

                        if !dossier.driftSummary.isEmpty {
                            Text(verbatim: dossier.driftSummary)
                                .font(.system(size: 10.5))
                                .foregroundStyle(dossier.isSuspectedCNDrift ? DS.Glass.Accent.coral : .secondary)
                        }
                    }
                }
            }
        }
        .padding(11)
        .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Glass.Radius.md, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: DS.Glass.Radius.md, style: .continuous)
                .strokeBorder(DS.Colors.cardBorder(colorScheme), lineWidth: 0.75)
        )
    }

    private func riskSpectrumGauge(score: Int, grade: String, level: InsightLevel) -> some View {
        let clamped = min(100, max(0, score))
        let ratio = CGFloat(clamped) / 100.0

        return VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text("综合风险系数")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                Text("（数值越低越纯净）")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                Spacer()
                Text(verbatim: "\(clamped)% · \(grade)")
                    .font(.system(size: 11, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(level.color)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                    .background(level.color.opacity(0.16), in: Capsule())
            }

            GeometryReader { geo in
                let w = max(60, geo.size.width)
                let pointerX = min(max(6, w * ratio), w - 6)

                ZStack(alignment: .leading) {
                    // 五段式光谱轨道：0-15 翠绿 / 15-30 浅绿 / 30-55 琥珀 / 55-75 橙红 / 75-100 绯红
                    HStack(spacing: 1.5) {
                        RoundedRectangle(cornerRadius: 4).fill(DS.Glass.Accent.emerald).frame(width: w * 0.15)
                        RoundedRectangle(cornerRadius: 2).fill(Color(red: 0.52, green: 0.86, blue: 0.44)).frame(width: w * 0.15)
                        RoundedRectangle(cornerRadius: 2).fill(DS.Glass.Accent.amber).frame(width: w * 0.25)
                        RoundedRectangle(cornerRadius: 2).fill(Color(red: 0.98, green: 0.52, blue: 0.26)).frame(width: w * 0.20)
                        RoundedRectangle(cornerRadius: 4).fill(DS.Glass.Accent.coral).frame(maxWidth: .infinity)
                    }
                    .frame(height: 8)
                    .clipShape(Capsule())

                    // 发光浮标指针
                    Circle()
                        .fill(Color.white)
                        .frame(width: 13, height: 13)
                        .overlay(Circle().strokeBorder(level.color, lineWidth: 2.5))
                        .shadow(color: level.color.opacity(0.6), radius: 4)
                        .offset(x: pointerX - 6.5)
                        .animation(DS.Motion.disclosure, value: clamped)
                }
            }
            .frame(height: 14)

            HStack {
                Text("0")
                Spacer()
                Text("15")
                Spacer()
                Text("30")
                Spacer()
                Text("55")
                Spacer()
                Text("75")
                Spacer()
                Text("100")
            }
            .font(.system(size: 9.5, design: .monospaced))
            .foregroundStyle(.tertiary)
        }
    }
}

// MARK: - 2. 批量 IP / 节点并发体检卡（最多 20 条，自动清洗 URL / 代理串 + 按纯净度排序 + CSV 导出）

struct BatchIPAuditCard: View {
    @ObservedObject var audit: IPPrivacyAuditService
    let maskPublicIPs: Bool
    var onToast: (String) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var rawInputText: String = ""

    private var parsedTargets: [String] {
        IPTargetParser.parseBatchTargets(from: rawInputText)
    }

    var body: some View {
        DSCard(padding: DS.Space.md) {
            VStack(alignment: .leading, spacing: DS.Space.md) {
                // 标题与快捷操作
                HStack(spacing: 8) {
                    Image(systemName: "rectangle.stack.badge.play.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(DS.Glass.Accent.blue)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("批量 IP / 节点并发纯净度体检")
                            .font(DS.Typography.sectionTitle)
                        Text("一次最多并发检测 20 条，支持粘贴 IP、域名、https:// 链接或 ip:port:user:pass 代理串，自动按风险值从低到高排序")
                            .font(DS.Typography.secondary)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()

                    Button("填入示例") {
                        rawInputText = "1.1.1.1\n8.8.8.8\nopenai.com\nclaude.ai\n208.67.222.222"
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(audit.isRunningBatchAudit)
                }

                // 多行输入框
                ZStack(alignment: .topLeading) {
                    if rawInputText.isEmpty {
                        Text("每行一条（也支持逗号或空格分隔），例如：\n1.1.1.1\nhttps://openai.com:443/v1\n154.21.87.197:1080:user:pass")
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(.tertiary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .allowsHitTesting(false)
                    }
                    TextEditor(text: $rawInputText)
                        .font(.system(size: 11.5, design: .monospaced))
                        .scrollContentBackground(.hidden)
                        .padding(6)
                }
                .frame(height: 92)
                .background(
                    RoundedRectangle(cornerRadius: DS.Glass.Radius.md, style: .continuous)
                        .fill(DS.Colors.controlTrack(colorScheme))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: DS.Glass.Radius.md, style: .continuous)
                        .strokeBorder(DS.Colors.cardBorder(colorScheme), lineWidth: 0.8)
                )

                // 控制栏
                HStack(spacing: 8) {
                    Text(verbatim: "已识别 \(parsedTargets.count) / \(IPTargetParser.maxBatchCount) 个有效公网目标")
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(parsedTargets.isEmpty ? .secondary : DS.Glass.Accent.blue)

                    if audit.isRunningBatchAudit {
                        ProgressView(value: Double(audit.batchCompletedCount), total: Double(max(1, audit.batchItems.count)))
                            .frame(width: 110)
                        Text(verbatim: "\(audit.batchCompletedCount)/\(audit.batchItems.count)")
                            .font(DS.Typography.monoCaption)
                            .foregroundStyle(.secondary)
                    }

                    Spacer()

                    if !audit.batchItems.isEmpty && !audit.isRunningBatchAudit {
                        Button {
                            let summary = audit.exportCleanBatchSummary(masked: maskPublicIPs)
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(summary, forType: .string)
                            onToast("已复制批量节点体检摘要")
                        } label: {
                            Label("复制摘要", systemImage: "doc.on.doc")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        Button {
                            exportCSVFile()
                        } label: {
                            Label("导出 CSV", systemImage: "tablecells.badge.ellipsis")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }

                    if audit.isRunningBatchAudit {
                        Button("停止") {
                            audit.cancelBatchAudit()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    } else {
                        Button {
                            audit.runBatchAudit(rawText: rawInputText)
                        } label: {
                            Label("开始批量体检", systemImage: "play.fill")
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(parsedTargets.isEmpty)
                    }
                }

                // 扫描结果列表
                if !audit.batchItems.isEmpty {
                    VStack(spacing: 4) {
                        // 表头
                        HStack(spacing: 8) {
                            Text("#").frame(width: 22, alignment: .center)
                            Text("目标 / 解析 IP").frame(minWidth: 140, maxWidth: .infinity, alignment: .leading)
                            Text("归属地 / ASN").frame(width: 180, alignment: .leading)
                            Text("属性鉴别").frame(width: 150, alignment: .leading)
                            Text("风险系数").frame(width: 96, alignment: .trailing)
                        }
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)

                        ForEach(Array(audit.batchItems.enumerated()), id: \.element.id) { idx, item in
                            batchResultRow(rank: idx + 1, item: item)
                        }
                    }
                    .padding(6)
                    .background(
                        RoundedRectangle(cornerRadius: DS.Glass.Radius.md, style: .continuous)
                            .fill(Color.black.opacity(colorScheme == .dark ? 0.22 : 0.04))
                    )
                }
            }
        }
    }

    private func batchResultRow(rank: Int, item: BatchIPAuditItem) -> some View {
        let shownTarget = maskPublicIPs ? Fmt.maskIP(item.rawTarget, masked: true) : item.rawTarget
        let shownIP = maskPublicIPs ? Fmt.maskIP(item.resolvedIP, masked: true) : item.resolvedIP

        return HStack(spacing: 8) {
            Text(verbatim: "\(rank)")
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundStyle(rank <= 3 && item.isCompleted && item.errorMessage == nil ? DS.Glass.Accent.emerald : .secondary)
                .frame(width: 22, alignment: .center)

            VStack(alignment: .leading, spacing: 1.5) {
                Text(verbatim: shownTarget)
                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                    .lineLimit(1)
                if !shownIP.isEmpty && shownIP != shownTarget {
                    Text(verbatim: shownIP)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .frame(minWidth: 140, maxWidth: .infinity, alignment: .leading)

            VStack(alignment: .leading, spacing: 1.5) {
                HStack(spacing: 4) {
                    Text(verbatim: item.flagEmoji).font(.system(size: 11))
                    Text(verbatim: item.locationText)
                        .font(.system(size: 11, weight: .medium))
                        .lineLimit(1)
                }
                Text(verbatim: "\(item.asnText) · \(item.orgName)")
                    .font(.system(size: 9.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(width: 180, alignment: .leading)

            HStack(spacing: 4) {
                if !item.isCompleted {
                    ProgressView().controlSize(.mini)
                    Text("探测中…").font(.system(size: 10)).foregroundStyle(.secondary)
                } else if let err = item.errorMessage {
                    Text(verbatim: err)
                        .font(.system(size: 10))
                        .foregroundStyle(DS.Glass.Accent.coral)
                } else {
                    Text(verbatim: item.dualISPClass.rawValue)
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(item.dualISPClass.level.color)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(item.dualISPClass.level.color.opacity(0.14), in: Capsule())

                    if let native = item.isNativeIP {
                        Text(native ? "原生" : "广播")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(native ? DS.Glass.Accent.emerald : DS.Glass.Accent.amber)
                            .padding(.horizontal, 5.5)
                            .padding(.vertical, 2)
                            .background((native ? DS.Glass.Accent.emerald : DS.Glass.Accent.amber).opacity(0.14), in: Capsule())
                    }
                }
            }
            .frame(width: 150, alignment: .leading)

            HStack(spacing: 5) {
                if item.isCompleted && item.errorMessage == nil {
                    Text(verbatim: "\(item.riskScore)%")
                        .font(.system(size: 11.5, weight: .bold, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(item.riskLevel.color)
                    Text(verbatim: item.gradeShort)
                        .font(.system(size: 10, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                        .frame(width: 18, height: 18)
                        .background(item.riskLevel.color, in: Circle())
                } else {
                    Text("—").foregroundStyle(.tertiary)
                }
            }
            .frame(width: 96, alignment: .trailing)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: DS.Glass.Radius.xs, style: .continuous)
                .fill(Color.white.opacity(colorScheme == .dark ? 0.035 : 0.55))
        )
    }

    private func exportCSVFile() {
        let csv = audit.exportBatchCSV(masked: maskPublicIPs)
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.nameFieldStringValue = "NetMeter-Batch-IP-Audit.csv"
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let url = panel.url {
            do {
                try csv.write(to: url, atomically: true, encoding: .utf8)
                onToast("已导出 CSV 报告")
            } catch {
                onToast("导出 CSV 失败：\(error.localizedDescription)")
            }
        }
    }
}
