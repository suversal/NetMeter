import AppKit
import SwiftUI

/// All-in-One 网络出口、解锁、隐私与链路质量体检中心
/// 融合 ip.net.coffee + ipcheck.ing + ping0.cc + ip.skk.moe + RegionRestrictionCheck + NatTypeTester + test-ipv6.com + Waveform Bufferbloat
struct IPAuditPageView: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var audit: IPPrivacyAuditService
    @Environment(\.colorScheme) private var colorScheme

    enum AuditSectionFilter: String, CaseIterable, Identifiable {
        case all = "全部"
        case ipPurity = "纯净黑名单"
        case unlock = "流媒体解锁"
        case splitAndMulti = "多源分流"
        case privacyLeaks = "泄露检测"
        case natAndIPv6 = "NAT/IPv6"
        case bufferbloat = "缓冲膨胀"

        var id: String { rawValue }
    }

    @State private var selectedFilter: AuditSectionFilter = .all
    @State private var hasTriggeredInitialRun: Bool = false
    @State private var copiedReportToast: Bool = false

    init(appState: AppState) {
        self.appState = appState
        self._audit = ObservedObject(wrappedValue: appState.ipAudit)
    }

    private func shouldShow(_ sec: AuditSectionFilter) -> Bool {
        selectedFilter == .all || selectedFilter == sec
    }

    private func maskIfNeeded(_ raw: String) -> String {
        guard audit.maskSensitiveIPs else { return raw }
        return Fmt.maskIP(raw, masked: true)
    }

    var body: some View {
        VStack(spacing: 0) {
            topSubbar
            Divider()

            ScrollView {
                LazyVStack(alignment: .leading, spacing: DS.Space.md) {
                    heroScoreOverviewCard

                    if shouldShow(.ipPurity) {
                        ipPurityAndBlacklistCard
                    }
                    if shouldShow(.unlock) {
                        streamingAndAIUnlockCard
                    }
                    if shouldShow(.splitAndMulti) {
                        multiSourceWaterfallCard
                        splitAndConnectivityMatrixCard
                    }
                    if shouldShow(.privacyLeaks) {
                        dnsLeakAuditCard
                        webrtcLeakAuditCard
                    }
                    if shouldShow(.natAndIPv6) {
                        natAndIPv6DualCard
                    }
                    if shouldShow(.bufferbloat) {
                        bufferbloatSpeedCard
                    }
                }
                .padding(DS.Space.md)
            }
        }
        .onAppear {
            let isAutomatedCapture = CommandLine.arguments.contains("--render-v4-screens")
                || CommandLine.arguments.contains("--verify-hover-layout")
            if !hasTriggeredInitialRun && !isAutomatedCapture && audit.globalExitProfile == nil {
                hasTriggeredInitialRun = true
                audit.runFullAudit(diagnostics: appState.diagnostics)
            }
        }
    }

    // MARK: - Top Control Subbar

    private var topSubbar: some View {
        HStack(spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 5) {
                    ForEach(AuditSectionFilter.allCases) { item in
                        DSFilterPill(
                            title: item.rawValue,
                            isSelected: selectedFilter == item
                        ) {
                            selectedFilter = item
                        }
                    }
                }
                .padding(.vertical, 2)
            }

            Spacer(minLength: 4)

            Button {
                let md = audit.exportMarkdownSummary()
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(md, forType: .string)
                copiedReportToast = true
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    copiedReportToast = false
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: copiedReportToast ? "checkmark.circle.fill" : "doc.on.doc")
                        .font(.system(size: 10.5, weight: .medium))
                    Text(copiedReportToast ? "已复制" : "复制报告")
                        .font(.system(size: 11, weight: .medium))
                }
                .foregroundStyle(copiedReportToast ? DS.Colors.statusNormal : .secondary)
                .padding(.horizontal, 8.5)
                .frame(height: 26)
                .background(DS.Colors.subtleFill(colorScheme), in: Capsule())
                .overlay(Capsule().strokeBorder(DS.Colors.cardBorder(colorScheme), lineWidth: 0.8))
            }
            .buttonStyle(.plain)
            .fixedSize()
            .dsTooltip("复制 Markdown 格式全景体检报告（自动遵循 IP 打码状态）", id: "ipaudit_copy_md", preferredEdge: .bottom)

            Button {
                audit.maskSensitiveIPs.toggle()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: audit.maskSensitiveIPs ? "eye.slash.fill" : "eye")
                        .font(.system(size: 10.5, weight: .medium))
                    Text(audit.maskSensitiveIPs ? "已打码" : "IP 打码")
                        .font(.system(size: 11, weight: .medium))
                }
                .foregroundStyle(audit.maskSensitiveIPs ? DS.Colors.download : .secondary)
                .padding(.horizontal, 8.5)
                .frame(height: 26)
                .background(DS.Colors.subtleFill(colorScheme), in: Capsule())
                .overlay(Capsule().strokeBorder(DS.Colors.cardBorder(colorScheme), lineWidth: 0.8))
            }
            .buttonStyle(.plain)
            .fixedSize()
            .dsTooltip("隐藏公网 IP 中间段，方便安全截图分享", id: "ipaudit_mask_toggle", preferredEdge: .bottom)

            Button {
                audit.runFullAudit(diagnostics: appState.diagnostics)
            } label: {
                HStack(spacing: 5) {
                    if audit.isRunningFullAudit {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: "bolt.shield.fill")
                            .font(.system(size: 11))
                    }
                    Text(audit.isRunningFullAudit ? "全面检测中…" : "一键全面体检")
                        .font(.system(size: 11.5, weight: .semibold))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 11)
                .frame(height: 26)
                .background(DS.Colors.downloadGradient, in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(audit.isRunningFullAudit)
            .fixedSize()
        }
        .padding(.horizontal, DS.Space.md)
        .frame(height: 40)
    }

    // MARK: - Hero Score Overview Card

    private var heroScoreOverviewCard: some View {
        let reachableCount = audit.splitItems.filter(\.reachable).count
        let warningCount = audit.splitItems.filter { $0.ruleWarning != nil }.count
        let unlockedCount = audit.streamingItems.filter { $0.state == .unlocked || $0.state == .partial }.count
        let streamingTested = audit.streamingItems.contains { $0.state != .pending }
        let hasScanned = audit.aiEvaluation.isEvaluated || audit.dnsLeakReport.isCompleted || audit.webrtcReport.isCompleted || reachableCount > 0
        let score = audit.overallHealthScore
        let ringTint: Color = !hasScanned ? DS.Colors.download : (score >= 85 ? DS.Colors.statusNormal : (score >= 65 ? DS.Colors.statusNotice : DS.Colors.statusAnomaly))

        let leakClean = audit.dnsLeakReport.isCompleted && audit.webrtcReport.isCompleted
            && audit.dnsLeakReport.level != .anomaly && audit.webrtcReport.level != .anomaly
        let leakAnyAnomaly = audit.dnsLeakReport.level == .anomaly || audit.webrtcReport.level == .anomaly

        return DSCard(padding: DS.Space.md) {
            HStack(spacing: DS.Space.md) {
                ZStack {
                    DSProgressRing(
                        progress: hasScanned ? (Double(score) / 100.0) : 0.0,
                        size: 56,
                        lineWidth: 5.5,
                        tint: ringTint,
                        showPercentageText: false
                    )
                    VStack(spacing: 0) {
                        Text(verbatim: hasScanned ? "\(score)" : "—")
                            .font(.system(size: 17, weight: .bold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(ringTint)
                        Text(hasScanned ? "健康分" : "待体检")
                            .font(.system(size: 8.5, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Text("All-in-One 出口纯净度、流媒体解锁、分流与隐私体检")
                            .font(.system(size: 14.5, weight: .bold))
                            .lineLimit(1)
                        if !hasScanned && !audit.isRunningFullAudit {
                            Text("点击右上角「一键全面体检」秒级扫描 8 大维度")
                                .font(DS.Typography.secondary)
                                .foregroundStyle(DS.Colors.download)
                                .lineLimit(1)
                        }
                    }

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            heroMiniPill(
                                title: "纯净与黑名单",
                                value: !audit.blacklistReport.isCompleted
                                    ? (audit.isCheckingBlacklist || audit.isCheckingIPProfile ? "检测中…" : "待检测")
                                    : (audit.blacklistReport.hitCount == 0 ? "0/\(audit.blacklistReport.nodes.count) 零拉黑" : "命中 \(audit.blacklistReport.hitCount) 项"),
                                level: !audit.blacklistReport.isCompleted ? .notice : audit.blacklistReport.level,
                                isScanning: !audit.blacklistReport.isCompleted && (audit.isCheckingBlacklist || audit.isCheckingIPProfile)
                            )
                            heroMiniPill(
                                title: "流媒体/AI解锁",
                                value: !streamingTested
                                    ? (audit.isCheckingStreaming ? "检测中…" : "待检测")
                                    : "\(unlockedCount)/\(audit.streamingItems.count) 解锁",
                                level: !streamingTested ? .notice : (unlockedCount >= 6 ? .normal : .notice),
                                isScanning: !streamingTested && audit.isCheckingStreaming
                            )
                            heroMiniPill(
                                title: "分流矩阵",
                                value: reachableCount == 0 && !audit.isCheckingSplitMatrix
                                    ? "待检测"
                                    : (reachableCount == 0 && audit.isCheckingSplitMatrix ? "检测中…" : "\(reachableCount)/\(audit.splitItems.count) 可达" + (warningCount > 0 ? " · \(warningCount)提示" : "")),
                                level: reachableCount == 0 ? .notice : (warningCount > 0 ? .notice : .normal),
                                isScanning: reachableCount == 0 && audit.isCheckingSplitMatrix
                            )
                            heroMiniPill(
                                title: "防泄露",
                                value: !(audit.dnsLeakReport.isCompleted || audit.webrtcReport.isCompleted)
                                    ? (audit.isCheckingDNSLeak || audit.isCheckingWebRTC ? "检测中…" : "待检测")
                                    : (leakAnyAnomaly ? "发现泄露" : (leakClean ? "双通道安全" : "部分完成")),
                                level: leakAnyAnomaly ? .anomaly : (leakClean ? .normal : .notice),
                                isScanning: !(audit.dnsLeakReport.isCompleted || audit.webrtcReport.isCompleted) && (audit.isCheckingDNSLeak || audit.isCheckingWebRTC)
                            )
                            heroMiniPill(
                                title: "NAT / IPv6",
                                value: !audit.natReport.isCompleted && !audit.ipv6Report.isCompleted
                                    ? (audit.isCheckingNAT || audit.isCheckingIPv6 ? "检测中…" : "待检测")
                                    : "\(shortNATLabel(audit.natReport.natTypeTitle)) · v6 \(audit.ipv6Report.scoreOutOfTen)/10",
                                level: !audit.natReport.isCompleted ? .notice : audit.natReport.level,
                                isScanning: !audit.natReport.isCompleted && (audit.isCheckingNAT || audit.isCheckingIPv6)
                            )
                            heroMiniPill(
                                title: "缓冲膨胀",
                                value: audit.bufferbloatReport.isRunning
                                    ? "测速中…"
                                    : (audit.bufferbloatReport.isCompleted ? "\(audit.bufferbloatReport.grade) 级" : "按需手动"),
                                level: audit.bufferbloatReport.isCompleted ? audit.bufferbloatReport.level : .normal,
                                isScanning: audit.bufferbloatReport.isRunning
                            )
                        }
                    }
                }

                Spacer(minLength: 0)
            }
        }
    }

    private func shortNATLabel(_ full: String) -> String {
        if full.contains("NAT 1") { return "NAT 1" }
        if full.contains("NAT 2/3") { return "锥形 NAT" }
        if full.contains("NAT 4") { return "对称 NAT" }
        if full.contains("Open Internet") { return "公网直通" }
        if full.contains("Blocked") || full.contains("阻断") { return "UDP 阻断" }
        return "常规 NAT"
    }

    private func heroMiniPill(title: String, value: String, level: InsightLevel, isScanning: Bool = false) -> some View {
        let dotColor = isScanning ? DS.Colors.download : level.color
        return HStack(spacing: 4.5) {
            Circle()
                .fill(dotColor)
                .frame(width: 6, height: 6)
            Text(verbatim: "\(title):")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.secondary)
            Text(verbatim: value)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(isScanning ? DS.Colors.download : .primary)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3.5)
        .background(DS.Colors.subtleFill(colorScheme), in: Capsule())
        .overlay(Capsule().strokeBorder(DS.Colors.cardBorder(colorScheme), lineWidth: 0.7))
        .fixedSize()
    }

    // MARK: - 1. 双出口画像 + 原生/广播鉴别 + AI 风控 + 全球 DNSBL 黑名单 (ping0.cc / IP.Check.Place)

    private var ipPurityAndBlacklistCard: some View {
        let bl = audit.blacklistReport
        return DSCard(padding: DS.Space.md) {
            VStack(alignment: .leading, spacing: DS.Space.md) {
                HStack {
                    Image(systemName: "person.text.rectangle.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(DS.Colors.download)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("双出口 IP 画像、原生/广播属性与全球黑名单审计")
                            .font(DS.Typography.sectionTitle)
                        Text("核对家宽 ISP / 机房 Hosting、RDAP 原生 IP vs BGP 广播 IP、AI 风控信任度及 6 大国际反滥用 DNSBL 黑名单")
                            .font(DS.Typography.secondary)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()
                    Button {
                        Task { await audit.runIPAndAIRiskCheck(diagnostics: appState.diagnostics) }
                    } label: {
                        HStack(spacing: 4) {
                            if audit.isCheckingIPProfile || audit.isCheckingBlacklist { ProgressView().controlSize(.mini) }
                            Text("重测纯净度")
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .fixedSize()
                }

                HStack(alignment: .top, spacing: DS.Space.md) {
                    exitProfileColumn(
                        badgeTitle: "国内宽带直连出口",
                        fallbackIP: appState.diagnostics.directPublicIP,
                        profile: audit.directProfile,
                        nativeness: nil,
                        accent: DS.Colors.upload
                    )

                    exitProfileColumn(
                        badgeTitle: "全局默认 / 代理出口",
                        fallbackIP: appState.diagnostics.proxyPublicIP,
                        profile: audit.globalExitProfile,
                        nativeness: bl.nativeness.isEvaluated ? bl.nativeness : nil,
                        accent: DS.Colors.download
                    )
                }

                // AI 平台风控与时区核验条
                let ai = audit.aiEvaluation
                VStack(alignment: .leading, spacing: 7) {
                    HStack(spacing: 8) {
                        DSStatusBadge(
                            level: ai.level,
                            customText: (!ai.isEvaluated && audit.isCheckingIPProfile) ? "AI 风控：检测中…" : "AI 风控：\(ai.gradeLabel)"
                        )

                        Text(verbatim: "ChatGPT: \(ai.chatgptExitLoc)")
                            .font(DS.Typography.monoCaption)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2.5)
                            .background(DS.Colors.subtleFill(colorScheme), in: Capsule())

                        Text(verbatim: "Claude: \(ai.claudeExitLoc)")
                            .font(DS.Typography.monoCaption)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2.5)
                            .background(DS.Colors.subtleFill(colorScheme), in: Capsule())

                        Text(verbatim: "时区: \(ai.systemTimezone) vs \(ai.exitTimezone)")
                            .font(DS.Typography.monoCaption)
                            .foregroundStyle(ai.timezoneConsistent ? DS.Colors.statusNormal : .secondary)
                            .lineLimit(1)

                        Spacer(minLength: 0)
                    }

                    ForEach(ai.findings, id: \.self) { note in
                        HStack(alignment: .top, spacing: 6) {
                            Text("•").foregroundStyle(.secondary)
                            Text(verbatim: note)
                                .font(DS.Typography.secondary)
                                .foregroundStyle(.primary.opacity(0.88))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .padding(10)
                .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control + 2, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: DS.Radius.control + 2, style: .continuous)
                        .strokeBorder(DS.Colors.cardBorder(colorScheme), lineWidth: 0.8)
                )

                // DNSBL 全球反滥用黑名单核查矩阵
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Text("全球 RBL 黑名单与欺诈风控核查")
                            .font(.system(size: 12, weight: .semibold))
                        DSStatusBadge(
                            level: bl.level,
                            customText: (!bl.isCompleted && (audit.isCheckingBlacklist || audit.isCheckingIPProfile)) ? "检测中…" : bl.riskLabel
                        )
                        if !bl.nativeness.netName.isEmpty {
                            Text(verbatim: "RDAP 网段: \(bl.nativeness.netName)")
                                .font(DS.Typography.monoCaption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer()
                    }

                    Text(verbatim: bl.summaryText)
                        .font(DS.Typography.secondary)
                        .foregroundStyle(.secondary)

                    if !bl.nodes.isEmpty {
                        LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 7) {
                            ForEach(bl.nodes) { node in
                                HStack(spacing: 6) {
                                    Image(systemName: node.isListed ? "xmark.octagon.fill" : "checkmark.seal.fill")
                                        .font(.system(size: 11.5))
                                        .foregroundStyle(node.isListed ? DS.Colors.statusAnomaly : DS.Colors.statusNormal)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(verbatim: node.provider)
                                            .font(.system(size: 11.5, weight: .semibold))
                                            .lineLimit(1)
                                        Text(verbatim: node.category)
                                            .font(.system(size: 9.5))
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                    Spacer(minLength: 2)
                                    Text(node.isListed ? "拉黑" : "干净")
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(node.isListed ? DS.Colors.statusAnomaly : DS.Colors.statusNormal)
                                }
                                .padding(.horizontal, 9)
                                .padding(.vertical, 6.5)
                                .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
                                        .strokeBorder(node.isListed ? DS.Colors.statusAnomaly.opacity(0.45) : DS.Colors.cardBorder(colorScheme), lineWidth: 0.8)
                                )
                            }
                        }
                    }
                }
            }
        }
    }

    private func exitProfileColumn(
        badgeTitle: String,
        fallbackIP: String,
        profile: ExitIPProfile?,
        nativeness: IPNativenessInfo?,
        accent: Color
    ) -> some View {
        let rawIP = profile?.ip.isEmpty == false ? profile!.ip : fallbackIP
        let shownIP: String = {
            if rawIP.contains(".") { return maskIfNeeded(rawIP) }
            if rawIP == "未开启代理" { return rawIP }
            return audit.isCheckingIPProfile ? "探测中…" : "待检测"
        }()

        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 5) {
                Text(badgeTitle)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(accent)
                Spacer(minLength: 4)
                if let nat = nativeness, nat.isEvaluated {
                    let natTint = nat.isNativeIP ? DS.Colors.statusNormal : DS.Colors.statusNotice
                    Text(verbatim: nat.badgeText)
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(natTint)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(natTint.opacity(0.14), in: Capsule())
                        .lineLimit(1)
                }
                if let p = profile {
                    Text(verbatim: p.ipTypeBadge)
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(p.isHostingDatacenter ? DS.Colors.statusNotice : DS.Colors.statusNormal)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background((p.isHostingDatacenter ? DS.Colors.statusNotice : DS.Colors.statusNormal).opacity(0.14), in: Capsule())
                        .lineLimit(1)
                }
            }

            HStack(spacing: 6) {
                Text(verbatim: profile?.flagEmoji ?? "🌐")
                    .font(.system(size: 18))
                Text(verbatim: shownIP.isEmpty ? "待检测" : shownIP)
                    .font(.system(size: 17, weight: .bold, design: .monospaced))
                    .textSelection(.enabled)
                    .lineLimit(1)
            }

            if let p = profile {
                Text(verbatim: p.locationDisplay)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                Text(verbatim: "\(p.asn.isEmpty ? "" : p.asn + " · ")\(p.org.isEmpty ? p.isp : p.org)")
                    .font(DS.Typography.monoCaption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            } else {
                Text("点击「一键全面体检」拉取 ASN、原生/广播属性与机房/家宽类型")
                    .font(DS.Typography.secondary)
                    .foregroundStyle(.tertiary)
                    .lineLimit(2)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control + 2, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: DS.Radius.control + 2, style: .continuous)
                .strokeBorder(accent.opacity(0.26), lineWidth: 0.9)
        )
    }

    // MARK: - 2. 全球流媒体与 AI 区域限制解锁检测 (RegionRestrictionCheck)

    private var streamingAndAIUnlockCard: some View {
        DSCard(padding: DS.Space.md) {
            VStack(alignment: .leading, spacing: DS.Space.md) {
                HStack {
                    Image(systemName: "play.tv.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(DS.Colors.statusNormal)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("全球流媒体与 AI 服务区域解锁实测")
                            .font(DS.Typography.sectionTitle)
                        Text("识别 Netflix 非自制剧/自制剧、YouTube 送中预警、TikTok 锁区、B站港澳台及 ChatGPT 客户端 API 机房拦截")
                            .font(DS.Typography.secondary)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()
                    Button {
                        Task { await audit.runStreamingUnlockCheck() }
                    } label: {
                        HStack(spacing: 4) {
                            if audit.isCheckingStreaming { ProgressView().controlSize(.mini) }
                            Text("检测流媒体解锁")
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .fixedSize()
                }

                LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
                    ForEach(audit.streamingItems) { item in
                        streamingUnlockCell(item)
                    }
                }
            }
        }
    }

    private func streamingUnlockCell(_ item: StreamingUnlockItem) -> some View {
        let tint = item.state.level.color
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Image(systemName: item.iconSymbol)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(item.state == .pending ? Color.secondary : tint)
                    .frame(width: 16)

                Text(verbatim: item.serviceName)
                    .font(.system(size: 12.5, weight: .bold))
                    .lineLimit(1)

                Spacer(minLength: 4)

                if item.isChecking {
                    ProgressView().controlSize(.mini)
                } else {
                    HStack(spacing: 4) {
                        if !item.regionCode.isEmpty {
                            Text(verbatim: item.regionCode)
                                .font(.system(size: 10, weight: .bold, design: .monospaced))
                                .foregroundStyle(.primary)
                                .padding(.horizontal, 5.5)
                                .padding(.vertical, 1.5)
                                .background(Color.primary.opacity(0.08), in: Capsule())
                        }
                        Text(verbatim: item.state.rawValue)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(item.state == .pending ? .secondary : tint)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background((item.state == .pending ? Color.secondary : tint).opacity(0.13), in: Capsule())
                    }
                    .fixedSize()
                }
            }

            HStack(spacing: 6) {
                Text(verbatim: item.detailNote)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 2)
                if let ms = item.latencyMs {
                    Text(String(format: "%.0f ms", ms))
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(.tertiary)
                        .fixedSize()
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control + 1, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: DS.Radius.control + 1, style: .continuous)
                .strokeBorder(item.state == .restricted || item.state == .blocked ? tint.opacity(0.36) : DS.Colors.cardBorder(colorScheme), lineWidth: 0.8)
        )
    }

    // MARK: - 3a. 多源国内外 IP 与 CDN POP 瀑布流对照 (ip.skk.moe / ipcheck.ing)

    private var multiSourceWaterfallCard: some View {
        DSCard(padding: DS.Space.md) {
            VStack(alignment: .leading, spacing: DS.Space.md) {
                HStack {
                    Image(systemName: "square.stack.3d.up.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(DS.Colors.download)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("多源 IP 对照与 CDN 边缘节点命中 (Multi-Source Waterfall)")
                            .font(DS.Typography.sectionTitle)
                        Text("对标 ip.skk.moe，并发请求 6 组国内外权威接口，直观核对国内 CDN 视角、海外视角与 Anycast 边缘机房 POP")
                            .font(DS.Typography.secondary)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()
                    Button {
                        Task { await audit.runMultiSourceWaterfallCheck() }
                    } label: {
                        HStack(spacing: 4) {
                            if audit.isCheckingMultiSources { ProgressView().controlSize(.mini) }
                            Text("刷新多源对照")
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .fixedSize()
                }

                LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
                    ForEach(audit.multiSources) { src in
                        VStack(alignment: .leading, spacing: 5) {
                            HStack(spacing: 5) {
                                Text(verbatim: src.scopeLabel)
                                    .font(.system(size: 9.5, weight: .semibold))
                                    .foregroundStyle(src.scopeLabel.contains("国内") ? DS.Colors.upload : DS.Colors.download)
                                    .padding(.horizontal, 5.5)
                                    .padding(.vertical, 1.5)
                                    .background((src.scopeLabel.contains("国内") ? DS.Colors.upload : DS.Colors.download).opacity(0.13), in: Capsule())
                                Text(verbatim: src.sourceName)
                                    .font(.system(size: 11.5, weight: .semibold))
                                    .lineLimit(1)
                                Spacer(minLength: 2)
                                if src.isChecking {
                                    ProgressView().controlSize(.mini)
                                } else if let ms = src.latencyMs {
                                    Text(String(format: "%.0f ms", ms))
                                        .font(.system(size: 10, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                }
                            }

                            Text(verbatim: src.ip.contains(".") || src.ip.contains(":") ? maskIfNeeded(src.ip) : src.ip)
                                .font(.system(size: 13.5, weight: .bold, design: .monospaced))
                                .textSelection(.enabled)
                                .lineLimit(1)

                            Text(verbatim: src.locationAndISP)
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)

                            if !src.edgeMeta.isEmpty {
                                Text(verbatim: src.edgeMeta)
                                    .font(.system(size: 9.5, design: .monospaced))
                                    .foregroundStyle(.tertiary)
                                    .lineLimit(1)
                            }
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                        .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control + 1, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: DS.Radius.control + 1, style: .continuous)
                                .strokeBorder(DS.Colors.cardBorder(colorScheme), lineWidth: 0.8)
                        )
                    }
                }
            }
        }
    }

    // MARK: - 3b. 15 站点分流与连通性矩阵

    private var splitAndConnectivityMatrixCard: some View {
        DSCard(padding: DS.Space.md) {
            VStack(alignment: .leading, spacing: DS.Space.md) {
                HStack {
                    Image(systemName: "arrow.triangle.branch")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(DS.Colors.lan)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("国内外主流服务连通性与分流规则实测")
                            .font(DS.Typography.sectionTitle)
                        Text("并发探测 15 个国内、国际开发与 AI 核心站点，验证 Clash / Surge / sing-box 规则是否正确执行国内外分流")
                            .font(DS.Typography.secondary)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()
                    Button {
                        Task { await audit.runSplitAndConnectivityCheck(diagnostics: appState.diagnostics) }
                    } label: {
                        HStack(spacing: 4) {
                            if audit.isCheckingSplitMatrix { ProgressView().controlSize(.mini) }
                            Text("刷新连通与分流")
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .fixedSize()
                }

                ForEach(SplitTargetCategory.allCases) { category in
                    let groupItems = audit.splitItems.filter { $0.category == category }
                    VStack(alignment: .leading, spacing: 7) {
                        Text(verbatim: category.rawValue)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(.secondary)

                        LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
                            ForEach(groupItems) { item in
                                splitSiteCell(item)
                            }
                        }
                    }
                }
            }
        }
    }

    private func splitSiteCell(_ item: SplitConnectivityItem) -> some View {
        let pathTint: Color = {
            switch item.actualPath {
            case .directCN: return DS.Colors.statusNormal
            case .proxied: return DS.Colors.download
            case .unreachable: return Color.secondary
            }
        }()

        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                if item.isChecking {
                    ProgressView().controlSize(.mini)
                } else {
                    Circle()
                        .fill(item.reachable ? (item.ruleWarning != nil ? DS.Colors.statusNotice : DS.Colors.statusNormal) : (item.latencyMs == nil && item.exitBadge == "—" ? Color.secondary.opacity(0.35) : DS.Colors.statusAnomaly))
                        .frame(width: 7, height: 7)
                }

                Text(verbatim: item.name)
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)

                Spacer(minLength: 2)

                if let ms = item.latencyMs {
                    Text(String(format: "%.0f ms", ms))
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(ms < 180 ? DS.Colors.statusNormal : (ms < 450 ? DS.Colors.download : DS.Colors.statusNotice))
                        .fixedSize()
                }
            }

            HStack(spacing: 5) {
                if item.reachable {
                    Text(verbatim: item.actualPath.rawValue)
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(pathTint)
                        .padding(.horizontal, 5.5)
                        .padding(.vertical, 1)
                        .background(pathTint.opacity(0.13), in: Capsule())
                        .fixedSize()
                }

                Text(verbatim: maskExitBadgeIfNeeded(item.exitBadge))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            if let warn = item.ruleWarning {
                Text(verbatim: "⚠️ \(warn)")
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(DS.Colors.statusNotice)
                    .lineLimit(2)
            }
        }
        .padding(9.5)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control + 1, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: DS.Radius.control + 1, style: .continuous)
                .strokeBorder(item.ruleWarning != nil ? DS.Colors.statusNotice.opacity(0.42) : DS.Colors.cardBorder(colorScheme), lineWidth: 0.8)
        )
    }

    private func maskExitBadgeIfNeeded(_ text: String) -> String {
        guard audit.maskSensitiveIPs else { return text }
        let pattern = #"\b(?:\d{1,3}\.){3}\d{1,3}\b"#
        guard let range = text.range(of: pattern, options: .regularExpression) else { return text }
        let ip = String(text[range])
        return text.replacingCharacters(in: range, with: Fmt.maskIP(ip, masked: true))
    }

    // MARK: - 4a. 权威 DNS 泄露 & EDNS 检测卡片

    private var dnsLeakAuditCard: some View {
        let rep = audit.dnsLeakReport
        return DSCard(padding: DS.Space.md) {
            VStack(alignment: .leading, spacing: DS.Space.md) {
                HStack {
                    Image(systemName: "eye.trianglebadge.exclamationmark")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(DS.Colors.upload)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("DNS 泄露与 EDNS 子网暴露自查")
                            .font(DS.Typography.sectionTitle)
                        Text("向多组随机唯一子域权威服务器发起查询，检查海外代理流量背后的真实递归 DNS 是否泄露了国内位置")
                            .font(DS.Typography.secondary)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()
                    Button {
                        Task { await audit.runDNSLeakCheck(diagnostics: appState.diagnostics) }
                    } label: {
                        HStack(spacing: 4) {
                            if audit.isCheckingDNSLeak { ProgressView().controlSize(.mini) }
                            Text("检测 DNS 泄露")
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .fixedSize()
                }

                if rep.isCompleted {
                    HStack(alignment: .top, spacing: 10) {
                        DSStatusBadge(level: rep.level)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(verbatim: rep.headline)
                                .font(.system(size: 12.5, weight: .bold))
                            Text(verbatim: rep.detail)
                                .font(DS.Typography.secondary)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer()
                        if rep.level == .anomaly {
                            Button("前往配置纯净 DNS…") {
                                appState.selectedDashboardSection = .networkControl
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .fixedSize()
                        }
                    }
                    .padding(11)
                    .background(rep.level.color.opacity(0.10), in: RoundedRectangle(cornerRadius: DS.Radius.control + 1, style: .continuous))

                    if !rep.observedServers.isEmpty {
                        VStack(spacing: 6) {
                            ForEach(rep.observedServers) { srv in
                                HStack(spacing: 10) {
                                    Circle()
                                        .fill(srv.isDomesticISP ? DS.Colors.statusNotice : DS.Colors.statusNormal)
                                        .frame(width: 7, height: 7)
                                    Text(verbatim: "递归 DNS: \(maskIfNeeded(srv.dnsIP))")
                                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                    Text(verbatim: srv.dnsGeo)
                                        .font(DS.Typography.secondary)
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    if !srv.ednsSubnet.isEmpty {
                                        Text(verbatim: "EDNS 子网: \(maskIfNeeded(srv.ednsSubnet)) (\(srv.ednsGeo))")
                                            .font(DS.Typography.monoCaption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 7)
                                .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
                            }
                        }
                    }
                } else {
                    Text("尚未执行 DNS 泄露检测。点击右上角「一键全面体检」或「检测 DNS 泄露」即可查看权威服务器捕获的真实解析出口。")
                        .font(DS.Typography.secondary)
                        .foregroundStyle(.tertiary)
                }
            }
        }
    }

    // MARK: - 4b. 双引擎 WebRTC & STUN 泄露检测卡片

    private var webrtcLeakAuditCard: some View {
        let rep = audit.webrtcReport
        return DSCard(padding: DS.Space.md) {
            VStack(alignment: .leading, spacing: DS.Space.md) {
                HStack {
                    Image(systemName: "video.badge.waveform.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(DS.Colors.statusNormal)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("WebRTC 与多节点 UDP STUN 泄露检测")
                            .font(DS.Typography.sectionTitle)
                        Text("同时运行「原生 RFC-5389 UDP STUN 多节点穿透」与「真实 WebKit 浏览器 RTCPeerConnection 候选地址提取」交叉验证")
                            .font(DS.Typography.secondary)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()
                    Button {
                        Task { await audit.runWebRTCLeakCheck(diagnostics: appState.diagnostics) }
                    } label: {
                        HStack(spacing: 4) {
                            if audit.isCheckingWebRTC { ProgressView().controlSize(.mini) }
                            Text("检测 WebRTC 泄露")
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .fixedSize()
                }

                if rep.isCompleted {
                    HStack(alignment: .top, spacing: 10) {
                        DSStatusBadge(level: rep.level)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(verbatim: rep.headline)
                                .font(.system(size: 12.5, weight: .bold))
                            Text(verbatim: rep.detail)
                                .font(DS.Typography.secondary)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer()
                    }
                    .padding(11)
                    .background(rep.level.color.opacity(0.10), in: RoundedRectangle(cornerRadius: DS.Radius.control + 1, style: .continuous))

                    LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
                        ForEach(rep.stunResults) { node in
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(verbatim: node.stunName)
                                        .font(.system(size: 12, weight: .semibold))
                                    Text(verbatim: node.stunServer)
                                        .font(DS.Typography.monoCaption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                VStack(alignment: .trailing, spacing: 2) {
                                    if let ip = node.reflexiveIP {
                                        Text(verbatim: maskIfNeeded(ip))
                                            .font(.system(size: 12, weight: .bold, design: .monospaced))
                                            .foregroundStyle(node.isRealISPLeak ? DS.Colors.statusAnomaly : .primary)
                                    } else {
                                        Text("已阻断 / 超时")
                                            .font(.system(size: 11, weight: .medium))
                                            .foregroundStyle(.secondary)
                                    }
                                    if let ms = node.latencyMs {
                                        Text(String(format: "UDP %.0f ms", ms))
                                            .font(DS.Typography.monoCaption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                            .padding(10)
                            .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
                                    .strokeBorder(node.isRealISPLeak ? DS.Colors.statusAnomaly.opacity(0.45) : DS.Colors.cardBorder(colorScheme), lineWidth: 0.8)
                            )
                        }
                    }

                    HStack(spacing: DS.Space.md) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("WebKit 浏览器局域网候选 (ICE host)")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.secondary)
                            Text(verbatim: rep.webKitHostCandidates.isEmpty ? "未暴露任何内网地址" : rep.webKitHostCandidates.joined(separator: ", "))
                                .font(DS.Typography.monoCaption)
                                .foregroundStyle(.primary.opacity(0.88))
                        }
                        Spacer()
                        VStack(alignment: .trailing, spacing: 2) {
                            Text("WebKit 浏览器外网候选 (ICE srflx)")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.secondary)
                            Text(verbatim: rep.webKitPublicCandidates.isEmpty
                                 ? "未暴露外网候选"
                                 : rep.webKitPublicCandidates.map { maskIfNeeded($0) }.joined(separator: ", "))
                                .font(DS.Typography.monoCaption)
                                .foregroundStyle(.primary.opacity(0.88))
                        }
                    }
                    .padding(10)
                    .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
                } else {
                    Text("尚未执行 WebRTC 泄露检测。点击「一键全面体检」或「检测 WebRTC 泄露」可模拟网页在零授权下通过 STUN 获取公网 IP 的真实情况。")
                        .font(DS.Typography.secondary)
                        .foregroundStyle(.tertiary)
                }
            }
        }
    }

    // MARK: - 5. 原生 UDP NAT 类型 (RFC 5780) & IPv6 10/10 就绪度双联卡片

    private var natAndIPv6DualCard: some View {
        DSCard(padding: DS.Space.md) {
            VStack(alignment: .leading, spacing: DS.Space.md) {
                HStack {
                    Image(systemName: "gamecontroller.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(DS.Colors.download)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("原生 UDP NAT 类型穿透与 IPv6 双栈就绪度")
                            .font(DS.Typography.sectionTitle)
                        Text("突破浏览器限制：同端口多 STUN 节点行为比对诊断联机打洞等级（Switch / PS5），并对标 test-ipv6.com 评估双栈 10 分制")
                            .font(DS.Typography.secondary)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()
                    Button {
                        Task { await audit.runNATAndIPv6Check(diagnostics: appState.diagnostics) }
                    } label: {
                        HStack(spacing: 4) {
                            if audit.isCheckingNAT || audit.isCheckingIPv6 { ProgressView().controlSize(.mini) }
                            Text("检测 NAT 与 IPv6")
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .fixedSize()
                }

                HStack(alignment: .top, spacing: DS.Space.md) {
                    // 左栏：RFC 5780 NAT 类型与主机联机评级
                    let nat = audit.natReport
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("UDP NAT 映射与联机打洞")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(DS.Colors.download)
                            Spacer()
                            if nat.isCompleted {
                                Text(verbatim: nat.consoleGrade)
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(nat.level.color)
                                    .padding(.horizontal, 6.5)
                                    .padding(.vertical, 2)
                                    .background(nat.level.color.opacity(0.14), in: Capsule())
                            }
                        }

                        Text(verbatim: (!nat.isCompleted && audit.isCheckingNAT) ? "正在探测 UDP STUN 行为…" : nat.natTypeTitle)
                            .font(.system(size: 15, weight: .bold))
                            .foregroundStyle(nat.isCompleted ? nat.level.color : (audit.isCheckingNAT ? DS.Colors.download : .primary))
                            .lineLimit(1)

                        if nat.isCompleted {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(verbatim: "映射行为: \(nat.mappingBehavior)")
                                    .font(DS.Typography.monoCaption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                Text(verbatim: "过滤策略: \(nat.filteringBehavior)")
                                    .font(DS.Typography.monoCaption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }

                            if !nat.mappedEndpoints.isEmpty {
                                VStack(alignment: .leading, spacing: 2) {
                                    ForEach(nat.mappedEndpoints, id: \.self) { ep in
                                        Text(verbatim: "• \(maskExitBadgeIfNeeded(ep))")
                                            .font(.system(size: 10, design: .monospaced))
                                            .foregroundStyle(.primary.opacity(0.85))
                                            .lineLimit(1)
                                    }
                                }
                                .padding(.vertical, 2)
                            }
                        }

                        Text(verbatim: nat.p2pVerdict)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control + 2, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: DS.Radius.control + 2, style: .continuous)
                            .strokeBorder(DS.Colors.cardBorder(colorScheme), lineWidth: 0.85)
                    )

                    // 右栏：test-ipv6.com 10/10 评分与 Happy Eyeballs
                    let v6 = audit.ipv6Report
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("IPv6 双栈就绪度 (test-ipv6)")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(DS.Colors.statusNormal)
                            Spacer()
                            Text(verbatim: v6.isCompleted ? "\(v6.scoreOutOfTen) / 10 分" : (audit.isCheckingIPv6 ? "评分中…" : "待评分"))
                                .font(.system(size: 11, weight: .bold, design: .monospaced))
                                .foregroundStyle(v6.isCompleted ? v6.level.color : (audit.isCheckingIPv6 ? DS.Colors.download : .secondary))
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background((v6.isCompleted ? v6.level.color : Color.secondary).opacity(0.14), in: Capsule())
                        }

                        Text(verbatim: (!v6.isCompleted && audit.isCheckingIPv6) ? "正在探测 IPv6 双栈与 Happy Eyeballs…" : v6.headline)
                            .font(.system(size: 13.5, weight: .bold))
                            .lineLimit(1)

                        if v6.ipv4RttMs != nil || v6.ipv6RttMs != nil {
                            HStack(spacing: 10) {
                                if let m4 = v6.ipv4RttMs {
                                    Text(String(format: "IPv4 握手: %.0f ms", m4))
                                        .font(DS.Typography.monoCaption)
                                        .foregroundStyle(.secondary)
                                }
                                if let m6 = v6.ipv6RttMs {
                                    Text(String(format: "IPv6 握手: %.0f ms", m6))
                                        .font(DS.Typography.monoCaption)
                                        .foregroundStyle(DS.Colors.statusNormal)
                                }
                            }
                        }

                        if !v6.checks.isEmpty {
                            VStack(alignment: .leading, spacing: 5) {
                                ForEach(v6.checks) { ck in
                                    HStack(spacing: 6) {
                                        Image(systemName: ck.passed ? "checkmark.circle.fill" : "minus.circle.fill")
                                            .font(.system(size: 11))
                                            .foregroundStyle(ck.passed ? DS.Colors.statusNormal : Color.secondary.opacity(0.6))
                                        Text(verbatim: ck.title)
                                            .font(.system(size: 11, weight: .medium))
                                            .lineLimit(1)
                                        Spacer(minLength: 4)
                                        Text(verbatim: ck.id == "v6_wan" && v6.publicIPv6.contains(":")
                                             ? maskIfNeeded(v6.publicIPv6)
                                             : ck.detail)
                                            .font(.system(size: 10, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                }
                            }
                        } else {
                            Text("自动检测公网单播 IPv6 地址、AAAA 域名解析与双栈域名 Happy Eyeballs 抢占优先级。")
                                .font(.system(size: 11))
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control + 2, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: DS.Radius.control + 2, style: .continuous)
                            .strokeBorder(DS.Colors.cardBorder(colorScheme), lineWidth: 0.85)
                    )
                }
            }
        }
    }

    // MARK: - 6. 带宽吞吐与 Bufferbloat 缓冲膨胀评级 (Waveform / speed.cloudflare.com)

    private var bufferbloatSpeedCard: some View {
        let bb = audit.bufferbloatReport
        return DSCard(padding: DS.Space.md) {
            VStack(alignment: .leading, spacing: DS.Space.md) {
                HStack {
                    Image(systemName: "gauge.with.dots.needle.67percent")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(DS.Colors.upload)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("网络吞吐与 Bufferbloat 缓冲膨胀评级 (A+ ~ F)")
                            .font(DS.Typography.sectionTitle)
                        Text("对标 Waveform 与 Cloudflare Speed：对比空载延迟与满载下载/上传期间的排队延迟飙升，精准定位团战跳 Ping 元凶")
                            .font(DS.Typography.secondary)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()
                    Button {
                        audit.runBufferbloatSpeedTest()
                    } label: {
                        HStack(spacing: 5) {
                            if bb.isRunning {
                                ProgressView().controlSize(.mini)
                            } else {
                                Image(systemName: "play.fill")
                                    .font(.system(size: 10))
                            }
                            Text(bb.isRunning ? "测速中…" : (bb.isCompleted ? "重新测速" : "开始缓冲膨胀测速"))
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(bb.isRunning)
                    .fixedSize()
                }

                if bb.isRunning {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(verbatim: bb.phaseText)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(DS.Colors.download)
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(DS.Colors.download.opacity(0.09), in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
                }

                if bb.isCompleted && bb.grade != "—" {
                    HStack(spacing: DS.Space.md) {
                        // A+ ~ F 评级大徽章
                        VStack(spacing: 3) {
                            Text("BUFFERBLOAT")
                                .font(.system(size: 8.5, weight: .bold))
                                .foregroundStyle(.secondary)
                            Text(verbatim: bb.grade)
                                .font(.system(size: 28, weight: .heavy, design: .rounded))
                                .foregroundStyle(bb.level.color)
                            Text("队列膨胀评级")
                                .font(.system(size: 9.5))
                                .foregroundStyle(.secondary)
                        }
                        .frame(width: 96, height: 82)
                        .background(bb.level.color.opacity(0.12), in: RoundedRectangle(cornerRadius: DS.Radius.control + 2, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: DS.Radius.control + 2, style: .continuous)
                                .strokeBorder(bb.level.color.opacity(0.38), lineWidth: 1)
                        )

                        // 三态延迟对比 + 速率指标
                        LazyVGrid(columns: [
                            GridItem(.flexible(), spacing: 8),
                            GridItem(.flexible(), spacing: 8),
                            GridItem(.flexible(), spacing: 8),
                            GridItem(.flexible(), spacing: 8),
                        ], spacing: 8) {
                            bloatMetricTile(
                                title: "空载基准延迟",
                                mainText: String(format: "%.0f ms", bb.unloadedMedianMs),
                                subText: String(format: "抖动 ±%.1f ms", bb.unloadedJitterMs),
                                accent: DS.Colors.statusNormal
                            )
                            bloatMetricTile(
                                title: "下载满载延迟",
                                mainText: String(format: "%.0f ms", bb.loadedDownloadMs),
                                subText: String(format: "膨胀 +%.0f ms", bb.downloadDeltaMs),
                                accent: bb.downloadDeltaMs < 40 ? DS.Colors.statusNormal : DS.Colors.statusNotice
                            )
                            bloatMetricTile(
                                title: "上传满载延迟",
                                mainText: String(format: "%.0f ms", bb.loadedUploadMs),
                                subText: String(format: "膨胀 +%.0f ms", bb.uploadDeltaMs),
                                accent: bb.uploadDeltaMs < 40 ? DS.Colors.statusNormal : DS.Colors.statusNotice
                            )
                            bloatMetricTile(
                                title: "实测吞吐带宽",
                                mainText: String(format: "↓ %.0f Mbps", bb.downloadMbps),
                                subText: String(format: "↑ %.1f Mbps", bb.uploadMbps),
                                accent: DS.Colors.download
                            )
                        }
                    }

                    HStack(spacing: 10) {
                        scenarioSuitabilityPill(title: "竞技网游 / FPS", ok: bb.gamingReady)
                        scenarioSuitabilityPill(title: "4K 视频会议", ok: bb.videoCallReady)
                        scenarioSuitabilityPill(title: "超清流媒体", ok: bb.streaming4KReady)
                        Text(verbatim: bb.adviceText)
                            .font(DS.Typography.secondary)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                        Spacer(minLength: 0)
                    }
                } else if !bb.isRunning {
                    HStack(spacing: 8) {
                        Image(systemName: "info.circle")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                        Text(verbatim: bb.adviceText + "（为避免后台消耗热点/宽带配额，此项仅在点击「开始缓冲膨胀测速」时运行，单次约消耗 18 MB 流量）")
                            .font(DS.Typography.secondary)
                            .foregroundStyle(.tertiary)
                    }
                }
            }
        }
    }

    private func bloatMetricTile(title: String, mainText: String, subText: String, accent: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Text(verbatim: mainText)
                .font(.system(size: 16, weight: .bold, design: .monospaced))
                .foregroundStyle(accent)
                .lineLimit(1)
            Text(verbatim: subText)
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control + 1, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: DS.Radius.control + 1, style: .continuous)
                .strokeBorder(DS.Colors.cardBorder(colorScheme), lineWidth: 0.8)
        )
    }

    private func scenarioSuitabilityPill(title: String, ok: Bool) -> some View {
        HStack(spacing: 4) {
            Image(systemName: ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .font(.system(size: 10.5))
                .foregroundStyle(ok ? DS.Colors.statusNormal : DS.Colors.statusNotice)
            Text(title)
                .font(.system(size: 10.5, weight: .semibold))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3.5)
        .background((ok ? DS.Colors.statusNormal : DS.Colors.statusNotice).opacity(0.12), in: Capsule())
        .fixedSize()
    }
}
