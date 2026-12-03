import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - 1. 任意目标 IP / 域名情报查询台卡片

struct CustomTargetIntelligenceCard: View {
    @ObservedObject var audit: IPPrivacyAuditService
    let maskPublicIPs: Bool
    @Binding var targetInput: String
    @Environment(\.colorScheme) private var colorScheme

    private func maskIfNeeded(_ raw: String) -> String {
        guard maskPublicIPs else { return raw }
        return Fmt.maskIP(raw, masked: true)
    }

    var body: some View {
        let rep = audit.customTargetReport
        DSCard(padding: DS.Space.md) {
            VStack(alignment: .leading, spacing: DS.Space.sm) {
                HStack(spacing: DS.Space.xs) {
                    Image(systemName: "magnifyingglass.circle.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(DS.Colors.download)
                    Text("任意 IP / 域名全球情报深查台")
                        .font(DS.Typography.sectionTitle)
                    Text("输入 VPS 落地 IP、可疑外联地址或域名，无需切换系统代理即可秒查血统、BGP 上游线路与 6 大黑名单")
                        .font(DS.Typography.secondary)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if rep.isCompleted || !rep.queryInput.isEmpty {
                        Button("收起结果") {
                            audit.clearCustomTargetReport()
                        }
                        .buttonStyle(.plain)
                        .font(DS.Typography.secondaryMedium)
                        .foregroundStyle(.secondary)
                    }
                }

                HStack(spacing: DS.Space.xs) {
                    TextField("输入任意 IPv4 / 域名（例如 1.1.1.1、openai.com 或待测新购 VPS IP）", text: $targetInput)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12, design: .monospaced))
                        .onSubmit {
                            audit.queryCustomTargetIP(targetInput)
                        }

                    ForEach(["1.1.1.1", "8.8.8.8", "openai.com"], id: \.self) { preset in
                        Button(preset) {
                            targetInput = preset
                            audit.queryCustomTargetIP(preset)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .fixedSize()
                    }

                    Button {
                        audit.queryCustomTargetIP(targetInput)
                    } label: {
                        HStack(spacing: 4) {
                            if rep.isQuerying { ProgressView().controlSize(.mini) }
                            Text(rep.isQuerying ? "深查中…" : "深查情报")
                                .font(.system(size: 11.5, weight: .semibold))
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.regular)
                    .disabled(rep.isQuerying || targetInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .fixedSize()
                }

                if let err = rep.errorMessage {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(DS.Colors.statusAnomaly)
                        Text(verbatim: err)
                            .font(DS.Typography.secondary)
                            .foregroundStyle(DS.Colors.statusAnomaly)
                    }
                } else if rep.isCompleted, let p = rep.profile {
                    Divider().opacity(0.55)
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            Text(verbatim: p.flagEmoji)
                                .font(.system(size: 18))
                            Text(verbatim: maskIfNeeded(p.ip))
                                .font(.system(size: 16, weight: .bold, design: .monospaced))
                                .textSelection(.enabled)
                            if rep.queryInput != p.ip {
                                Text(verbatim: "← \(rep.queryInput)")
                                    .font(DS.Typography.monoCaption)
                                    .foregroundStyle(.secondary)
                            }

                            let lin = rep.deepIntel.lineageClass
                            Text(verbatim: lin.rawValue)
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(lin.level.color)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(lin.level.color.opacity(0.14), in: Capsule())

                            if rep.blacklist.nativeness.isEvaluated {
                                let natOK = rep.blacklist.nativeness.isNativeIP
                                Text(verbatim: rep.blacklist.nativeness.badgeText)
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(natOK ? DS.Colors.statusNormal : DS.Colors.statusNotice)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background((natOK ? DS.Colors.statusNormal : DS.Colors.statusNotice).opacity(0.14), in: Capsule())
                            }

                            DSStatusBadge(level: rep.blacklist.level, customText: rep.blacklist.riskLabel)
                            Spacer()
                        }

                        HStack(spacing: DS.Space.md) {
                            Text(verbatim: "\(p.locationDisplay) · \(p.asn.isEmpty ? "" : p.asn + " ")\(p.org.isEmpty ? p.isp : p.org)")
                                .font(.system(size: 11.5, weight: .medium))
                            Spacer()
                            if !rep.deepIntel.ptrHostname.isEmpty {
                                Text(verbatim: "PTR: \(maskIfNeeded(rep.deepIntel.ptrHostname))")
                                    .font(DS.Typography.monoCaption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }

                        HStack(spacing: 6) {
                            Image(systemName: "point.3.connected.trianglepath.dotted")
                                .font(.system(size: 10.5))
                                .foregroundStyle(DS.Colors.download)
                            Text(verbatim: maskIfNeeded(rep.deepIntel.bgpRouteSummary))
                                .font(DS.Typography.secondary)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            Spacer()
                            ForEach(rep.deepIntel.upstreamBadges) { badge in
                                Text(verbatim: badge.label)
                                    .font(.system(size: 9.5, weight: .semibold))
                                    .foregroundStyle(badge.isPremiumRoute ? DS.Colors.upload : .secondary)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1.5)
                                    .background((badge.isPremiumRoute ? DS.Colors.upload : Color.primary).opacity(0.11), in: Capsule())
                            }
                        }
                    }
                    .padding(10)
                    .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control + 1, style: .continuous))
                }
            }
        }
    }
}

// MARK: - 2. 节点 A vs 节点 B 横向对比卡片（选节点神器）

struct NodeComparisonBannerCard: View {
    let nodeA: AuditNodeSnapshot
    let nodeB: AuditNodeSnapshot?
    let maskPublicIPs: Bool
    let onClear: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    private func maskIP(_ raw: String) -> String {
        maskPublicIPs ? Fmt.maskIP(raw, masked: true) : raw
    }

    var body: some View {
        DSCard(padding: DS.Space.md) {
            VStack(alignment: .leading, spacing: DS.Space.sm) {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.left.and.right.righttriangle.left.righttriangle.right.fill")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(DS.Colors.upload)
                    Text("代理节点 A / B 横向对比台")
                        .font(DS.Typography.sectionTitle)
                    Text("切换另一个代理节点后再次点击右上角「一键全面体检」，即可直观对比纯净度、解锁数与延迟优劣")
                        .font(DS.Typography.secondary)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer()
                    Button("取消钉住对比") {
                        onClear()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .fixedSize()
                }

                HStack(alignment: .top, spacing: DS.Space.md) {
                    snapshotColumn(title: "基准节点 A（已钉住）", snap: nodeA, compareAgainst: nodeB, accent: DS.Colors.upload)

                    if let b = nodeB, b.exitIP != nodeA.exitIP || b.capturedAt > nodeA.capturedAt.addingTimeInterval(2) {
                        snapshotColumn(title: "当前实测节点 B", snap: b, compareAgainst: nodeA, accent: DS.Colors.download)
                    } else {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("当前节点 B（等待切换复测）")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(.secondary)
                            Text("请前往代理客户端切换至待对比的候选节点，然后点击「一键全面体检」，此处将自动生成双节点 PK 结论。")
                                .font(DS.Typography.secondary)
                                .foregroundStyle(.tertiary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(12)
                        .frame(maxWidth: .infinity, minHeight: 112, alignment: .topLeading)
                        .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control + 1, style: .continuous))
                    }
                }
            }
        }
    }

    private func snapshotColumn(
        title: String,
        snap: AuditNodeSnapshot,
        compareAgainst other: AuditNodeSnapshot?,
        accent: Color
    ) -> some View {
        let scoreBetter = other.map { snap.healthScore > $0.healthScore } ?? false
        let unlockBetter = other.map { snap.unlockedCount > $0.unlockedCount } ?? false
        let riskBetter = other.map { snap.riskScore < $0.riskScore } ?? false

        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(accent)
                Spacer()
                Text(verbatim: "健康 \(snap.healthScore) 分")
                    .font(.system(size: 11, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(scoreBetter ? DS.Colors.statusNormal : .primary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background((scoreBetter ? DS.Colors.statusNormal : accent).opacity(0.14), in: Capsule())
            }

            HStack(spacing: 6) {
                Text(verbatim: snap.label)
                    .font(.system(size: 13, weight: .bold))
                    .lineLimit(1)
                Text(verbatim: maskIP(snap.exitIP))
                    .font(DS.Typography.monoCaption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            LazyVGrid(columns: [GridItem(.flexible(), spacing: 6), GridItem(.flexible(), spacing: 6)], spacing: 5) {
                metricChip("风控风险值", "\(snap.riskScore)/100 (越低越好)", highlightGood: riskBetter)
                metricChip("流媒体/AI解锁", "\(snap.unlockedCount)/\(snap.totalStreamingCount) 项", highlightGood: unlockBetter)
                metricChip("家宽血统与原生", "\(snap.isNativeIP ? "原生" : "广播") · \(snap.isSentToCN ? "已送中" : "未送中")", highlightGood: snap.isNativeIP && !snap.isSentToCN)
                metricChip(
                    "AI / QUIC / 延迟",
                    "GPT:\(snap.chatgptOK ? "✓" : "✕") Claude:\(snap.claudeOK ? "✓" : "✕") \(snap.avgSplitLatencyMs.map { String(format: "%.0fms", $0) } ?? "—")",
                    highlightGood: snap.chatgptOK && snap.claudeOK
                )
            }
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control + 1, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: DS.Radius.control + 1, style: .continuous)
                .strokeBorder(accent.opacity(0.30), lineWidth: 0.9)
        )
    }

    private func metricChip(_ k: String, _ v: String, highlightGood: Bool) -> some View {
        VStack(alignment: .leading, spacing: 1.5) {
            Text(k)
                .font(.system(size: 9.5))
                .foregroundStyle(.secondary)
            Text(verbatim: v)
                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(highlightGood ? DS.Colors.statusNormal : .primary)
                .lineLimit(1)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 4.5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
    }
}

// MARK: - 3. 现代加密协议栈、隧道阶差、Path MTU 与 6 大常用出站端口通透性卡片

struct ProtocolAndPortStackCard: View {
    @ObservedObject var audit: IPPrivacyAuditService
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let rep = audit.protocolStackReport
        DSCard(padding: DS.Space.md) {
            VStack(alignment: .leading, spacing: DS.Space.md) {
                HStack {
                    Image(systemName: "lock.shield.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(DS.Colors.download)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("现代加密协议栈、隧道接管阶差、Path MTU 与出站端口通透性")
                            .font(DS.Typography.sectionTitle)
                        Text("原生探测 HTTP/3 (QUIC)、TLS 1.3 + ECH 加密 SNI、不分片最大传输单元 (MTU) 及 SSH/邮件常用出站端口连通性")
                            .font(DS.Typography.secondary)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()
                    Button {
                        Task { await audit.runProtocolAndPortStackCheck() }
                    } label: {
                        HStack(spacing: 4) {
                            if audit.isCheckingProtocolStack { ProgressView().controlSize(.mini) }
                            Text("重测协议与端口")
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .fixedSize()
                }

                // 第一行：四大现代加密协议胶囊卡
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 4), spacing: 8) {
                    protoFeatureTile(
                        title: "HTTP/3 (QUIC)",
                        hintText: "基于 UDP 443 的新一代传输协议。注意：代理开启 QUIC 时浏览器偶尔会绕过分流暴露真实 UDP IP，AI 防封建议在代理客户端禁用 QUIC。",
                        hintId: "proto_hint_h3",
                        passed: rep.http3QuicSupported,
                        pending: !rep.isCompleted,
                        badge: rep.isCompleted ? (rep.http3QuicSupported ? "已启用" : "降级 H2") : (audit.isCheckingProtocolStack ? "探测中…" : "待检测"),
                        sub: rep.http3Detail
                    )
                    protoFeatureTile(
                        title: "TLS 握手协议",
                        hintText: "TLS 1.3 提供更快的首包握手与前向保密加密；若降级为 TLS 1.2 可能存在中间人代理拆包或老旧网关拦截。",
                        hintId: "proto_hint_tls13",
                        passed: rep.tls13Supported,
                        pending: !rep.isCompleted,
                        badge: rep.isCompleted ? rep.tlsVersionLabel : (audit.isCheckingProtocolStack ? "探测中…" : "待检测"),
                        sub: rep.tls13Supported ? "支持现代 0-RTT / AEAD 套件" : "等待边缘 TLS 握手核验"
                    )
                    protoFeatureTile(
                        title: "TLS ECH (加密 SNI)",
                        hintText: "Encrypted Client Hello 可加密 TLS 握手中的目标域名 (SNI)，防止运营商 DPI 窥探访问站点；需开启加密 DNS (DoH) 才能获取公钥。",
                        hintId: "proto_hint_ech",
                        passed: rep.echSupported,
                        pending: !rep.isCompleted,
                        badge: rep.isCompleted ? (rep.echSupported ? "支持 ECH" : "明文 SNI") : (audit.isCheckingProtocolStack ? "探测中…" : "待检测"),
                        sub: rep.echDetail
                    )
                    protoFeatureTile(
                        title: "Path MTU 不分片上限",
                        hintText: "单包最大传输单元（标准以太网为 1500B）。开启 TUN 虚拟网卡或 WireGuard 套娃若 MTU 过低/黑洞，会导致网页卡白屏或 SSH 大包断流。",
                        hintId: "proto_hint_mtu",
                        passed: rep.mtuLevel == .normal,
                        pending: !rep.isCompleted,
                        badge: rep.isCompleted ? (rep.pathMTU > 0 ? "\(rep.pathMTU) Bytes" : "ICMP 受限") : (audit.isCheckingProtocolStack ? "探测中…" : "待检测"),
                        sub: rep.mtuGradeLabel
                    )
                }

                // 第二行：原生客户端独占 —— 隧道接管 RTT 阶差拆解条
                if rep.isCompleted {
                    HStack(spacing: 8) {
                        Image(systemName: rep.isLocalProxyIntercepted ? "point.topleft.down.curvedto.point.bottomright.up" : "cable.connector.horizontal")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(rep.isLocalProxyIntercepted ? DS.Colors.download : DS.Colors.statusNormal)
                        Text(verbatim: rep.tunnelOverheadSummary)
                            .font(.system(size: 11.5, weight: .medium))
                        Spacer()
                        Text(verbatim: rep.mtuDetail)
                            .font(DS.Typography.secondary)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
                }

                // 第三行：6 大高频出站端口封禁雷达 (SSH 22 / SMTPS 465 / SMTP 587 / DoT 853 / QUIC 443 / NTP 123)
                VStack(alignment: .leading, spacing: 6) {
                    Text("高危与常用出站端口封禁探测（排查 git push SSH 超时、邮件客户端发不出信、加密 DNS 被拦）")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.secondary)

                    LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 7) {
                        ForEach(rep.portItems) { p in
                            HStack(spacing: 7) {
                                if p.isChecking {
                                    ProgressView().controlSize(.mini)
                                } else {
                                    Image(systemName: !rep.isCompleted ? "circle.dashed" : (p.isOpen ? "checkmark.circle.fill" : "xmark.octagon.fill"))
                                        .font(.system(size: 12))
                                        .foregroundStyle(!rep.isCompleted ? .secondary : (p.isOpen ? DS.Colors.statusNormal : DS.Colors.statusAnomaly))
                                }

                                VStack(alignment: .leading, spacing: 1) {
                                    HStack(spacing: 4) {
                                        Text(verbatim: p.serviceName)
                                            .font(.system(size: 11.5, weight: .semibold))
                                        Text(verbatim: p.protoAndPort)
                                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                            .foregroundStyle(DS.Colors.download)
                                    }
                                    Text(verbatim: p.usageHint)
                                        .font(.system(size: 9.5))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer(minLength: 2)
                                VStack(alignment: .trailing, spacing: 1) {
                                    Text(verbatim: p.statusText)
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(!rep.isCompleted ? .secondary : (p.isOpen ? DS.Colors.statusNormal : DS.Colors.statusAnomaly))
                                    if let ms = p.latencyMs {
                                        Text(String(format: "%.0f ms", ms))
                                            .font(.system(size: 9.5, design: .monospaced))
                                            .foregroundStyle(.tertiary)
                                    }
                                }
                            }
                            .padding(.horizontal, 9)
                            .padding(.vertical, 7)
                            .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
                                    .strokeBorder((rep.isCompleted && !p.isOpen) ? DS.Colors.statusAnomaly.opacity(0.4) : DS.Colors.cardBorder(colorScheme), lineWidth: 0.8)
                            )
                        }
                    }
                }
            }
        }
    }

    private func protoFeatureTile(
        title: String,
        hintText: String? = nil,
        hintId: String = "",
        passed: Bool,
        pending: Bool,
        badge: String,
        sub: String
    ) -> some View {
        let tint: Color = pending ? .secondary : (passed ? DS.Colors.statusNormal : DS.Colors.statusNotice)
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 3.5) {
                Text(title)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if let hintText, !hintId.isEmpty {
                    DSInfoHint(text: hintText, id: hintId)
                }
                Spacer(minLength: 2)
                Text(verbatim: badge)
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(tint)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(tint.opacity(0.14), in: Capsule())
                    .lineLimit(1)
            }
            Text(verbatim: sub)
                .font(.system(size: 10.5))
                .foregroundStyle(.primary.opacity(0.86))
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .frame(maxWidth: .infinity, minHeight: 62, alignment: .topLeading)
        .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control + 1, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: DS.Radius.control + 1, style: .continuous)
                .strokeBorder(DS.Colors.cardBorder(colorScheme), lineWidth: 0.8)
        )
    }
}

// MARK: - 4. 一键生成高清极客风社交分享体检卡片图 (Retina 2x PNG)

@MainActor
enum IPAuditShareExporter {
    static func copyShareCardImageToPasteboard(audit: IPPrivacyAuditService, maskIPs: Bool) -> Bool {
        guard let nsImage = renderShareCardImage(audit: audit, maskIPs: maskIPs) else { return false }
        let pb = NSPasteboard.general
        pb.clearContents()
        return pb.writeObjects([nsImage])
    }

    static func saveShareCardImageInteractive(audit: IPPrivacyAuditService, maskIPs: Bool) {
        guard let nsImage = renderShareCardImage(audit: audit, maskIPs: maskIPs),
              let tiff = nsImage.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let pngData = rep.representation(using: .png, properties: [:]) else {
            return
        }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = "NetMeter-IP-Audit-\(Fmt.dayKeyFormatter.string(from: Date())).png"
        if panel.runModal() == .OK, let url = panel.url {
            try? pngData.write(to: url, options: .atomic)
        }
    }

    static func renderShareCardImage(audit: IPPrivacyAuditService, maskIPs: Bool) -> NSImage? {
        let view = IPAuditShareCardGraphic(audit: audit, maskIPs: maskIPs)
            .environment(\.colorScheme, .dark)
            .environment(\.dsPalette, DS.activePalette)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 2.0
        return renderer.nsImage
    }
}

private struct IPAuditShareCardGraphic: View {
    let audit: IPPrivacyAuditService
    let maskIPs: Bool
    @Environment(\.dsPalette) private var dsPalette

    private func fmtIP(_ raw: String) -> String {
        guard !raw.isEmpty else { return "—" }
        return maskIPs ? Fmt.maskIP(raw, masked: true) : raw
    }

    var body: some View {
        let _ = dsPalette
        let g = audit.globalExitProfile ?? audit.directProfile
        let bl = audit.blacklistReport
        let deep = audit.deepIntelReport
        let proto = audit.protocolStackReport
        let hasScanned = audit.hasAnyCompletedDimension
        let score = audit.overallHealthScore
        let unlocked = audit.streamingItems.filter { $0.state == .unlocked || $0.state == .partial }.count
        let scoreTint: Color = !hasScanned
            ? DS.Colors.downloadBright
            : (score >= 85 ? DS.Colors.statusNormal : (score >= 65 ? DS.Colors.statusNotice : DS.Colors.statusAnomaly))

        VStack(alignment: .leading, spacing: 14) {
            // Header
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text("NetMeter 3.5 · 全景 IP 纯净度与解锁体检卡")
                            .font(.system(size: 16, weight: .bold, design: .rounded))
                            .foregroundStyle(.white)
                        if maskIPs {
                            Text("IP 已脱敏保护")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(DS.Colors.downloadBright)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(DS.Colors.download.opacity(0.18), in: Capsule())
                        }
                    }
                    Text(verbatim: "生成时间 \(Fmt.fullDateTimeFormatter.string(from: Date())) · 原生零依赖多协议实测")
                        .font(.system(size: 10.5, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(.white.opacity(0.60))
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 1) {
                    Text(verbatim: hasScanned ? "\(score)" : "—")
                        .font(.system(size: 28, weight: .heavy, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(scoreTint)
                    Text(hasScanned ? "综合健康分 / 100" : "尚未执行体检")
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.65))
                }
            }

            Divider().background(Color.white.opacity(0.15))

            // Primary Exit & Lineage
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("当前全局出口画像")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(DS.Colors.uploadBright)
                    Text(verbatim: "\(g?.flagEmoji ?? "🌐") \(fmtIP(g?.ip ?? "待检测"))")
                        .font(.system(size: 17, weight: .bold, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(.white)
                    Text(verbatim: "\(g?.locationDisplay ?? "—") · \(g?.asn ?? "") \(g?.org ?? g?.isp ?? "")")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.white.opacity(0.75))
                        .lineLimit(1)
                }
                .padding(11)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                VStack(alignment: .leading, spacing: 5) {
                    shareBadgeRow("血统与原生性", "\(deep.isCompleted ? deep.lineageClass.rawValue : (g?.ipTypeBadge ?? "—")) · \(bl.isCompleted ? bl.nativeness.badgeText : "待检测")")
                    shareBadgeRow("Google 定位与风控", deep.isCompleted ? "\(deep.googleDriftLabel) · \(deep.googleRiskBadge)" : "待检测")
                    shareBadgeRow("黑名单与 BGP 上游", bl.isCompleted ? "RBL 命中 \(bl.hitCount)/\(max(6, bl.nodes.count)) · \(fmtIP(deep.bgpRouteSummary))" : "RBL 待检测 · \(fmtIP(deep.bgpRouteSummary))")
                }
                .padding(11)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }

            // 16 Streaming & AI Unlocks
            VStack(alignment: .leading, spacing: 6) {
                Text("流媒体、AI 与区域服务解锁 (\(unlocked)/\(audit.streamingItems.count))")
                    .font(.system(size: 11, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(0.75))

                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 4), spacing: 6) {
                    ForEach(audit.streamingItems) { item in
                        let ok = item.state == .unlocked || item.state == .partial
                        HStack(spacing: 4) {
                            Circle()
                                .fill(item.state == .pending ? DS.Colors.unclassified : (ok ? DS.Colors.statusNormal : DS.Colors.statusAnomaly))
                                .frame(width: 6, height: 6)
                            Text(verbatim: item.serviceName)
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                            Spacer(minLength: 2)
                            Text(verbatim: item.regionCode.isEmpty ? item.state.rawValue : item.regionCode)
                                .font(.system(size: 9, weight: .bold, design: .monospaced))
                                .foregroundStyle(ok ? DS.Colors.statusNormal : .white.opacity(0.6))
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 5)
                        .background(Color.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                }
            }

            // Protocol, Privacy, NAT & IPv6 Footer
            let hasPrivacyScan = audit.dnsLeakReport.isCompleted || audit.webrtcReport.isCompleted
            let privacyText: String = !hasPrivacyScan
                ? "待检测"
                : ((audit.dnsLeakReport.level == .anomaly || audit.webrtcReport.level == .anomaly) ? "存在泄露" : "安全隔离")
            let v6ScoreText: String = audit.ipv6Report.isCompleted ? "\(audit.ipv6Report.scoreOutOfTen)/10" : "待评分"
            let bloatText: String = audit.bufferbloatReport.isCompleted ? ("膨胀 " + audit.bufferbloatReport.grade) : "待检测"
            HStack(spacing: 8) {
                footerStat("HTTP/3 QUIC", proto.isCompleted ? (proto.http3QuicSupported ? "支持" : "受阻") : "—")
                footerStat("TLS / ECH", proto.isCompleted ? "\(proto.tlsVersionLabel) · \(proto.echSupported ? "ECH" : "明文")" : "—")
                footerStat("Path MTU", proto.pathMTU > 0 ? "\(proto.pathMTU) B" : (proto.isCompleted ? "常规" : "—"))
                footerStat("DNS / WebRTC", privacyText)
                footerStat("UDP NAT / IPv6", "\(v6ScoreText) · \(bloatText)")
            }
        }
        .padding(20)
        .frame(width: 720)
        .background(
            LinearGradient(
                colors: [
                    DS.Colors.brandNavyTop,
                    DS.Colors.brandNavyBottom,
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(DS.Colors.download.opacity(0.28), lineWidth: 1)
        )
    }

    private func shareBadgeRow(_ k: String, _ v: String) -> some View {
        HStack(spacing: 5) {
            Text("\(k):")
                .font(.system(size: 9.5, weight: .medium))
                .foregroundStyle(.white.opacity(0.55))
            Text(verbatim: v)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.white.opacity(0.92))
                .lineLimit(1)
        }
    }

    private func footerStat(_ k: String, _ v: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(k)
                .font(.system(size: 9))
                .foregroundStyle(.white.opacity(0.55))
            Text(verbatim: v)
                .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                .foregroundStyle(.white)
                .lineLimit(1)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
    }
}
