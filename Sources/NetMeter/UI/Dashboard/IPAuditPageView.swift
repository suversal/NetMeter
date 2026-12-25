import AppKit
import SwiftUI

/// 网络出口、服务解锁、隐私与链路质量综合体检中心
/// 融合 ip.net.coffee + ipcheck.ing + ping0.cc + ip.skk.moe + RegionRestrictionCheck + NatTypeTester + test-ipv6.com + Waveform Bufferbloat
struct IPAuditPageView: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var audit: IPPrivacyAuditService
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dsBandwidthUnit) private var dsBandwidthUnit

    enum AuditTabGroup: String, CaseIterable, Identifiable {
        case overview = "出口概况"
        case privacy = "隐私安全"
        case unlock = "服务解锁"
        case linkQuality = "链路质量"
        case advanced = "高级工具"

        var id: String { rawValue }

        var knowledgeFilter: AuditSectionFilter {
            switch self {
            case .overview: return .ipPurity
            case .privacy: return .privacyLeaks
            case .unlock: return .unlock
            case .linkQuality: return .bufferbloat
            case .advanced: return .vpsBench
            }
        }
    }

    enum AuditSectionFilter: String, CaseIterable, Identifiable {
        case all = "全部"
        case batchScan = "批量体检"
        case vpsBench = "VPS 验机"
        case ipPurity = "纯净黑名单"
        case unlock = "流媒体解锁"
        case protocolPorts = "协议与端口"
        case splitAndMulti = "多源分流"
        case privacyLeaks = "泄露检测"
        case natAndIPv6 = "NAT/IPv6"
        case bufferbloat = "缓冲膨胀"

        var id: String { rawValue }

        var tabGroup: AuditTabGroup {
            switch self {
            case .all, .ipPurity: return .overview
            case .privacyLeaks, .natAndIPv6: return .privacy
            case .unlock, .splitAndMulti: return .unlock
            case .protocolPorts, .bufferbloat: return .linkQuality
            case .batchScan, .vpsBench: return .advanced
            }
        }
    }

    @State private var selectedGroup: AuditTabGroup
    @State private var shareFeedbackToast: String? = nil
    @State private var showCustomLookupBar: Bool = false
    @State private var customTargetInput: String = ""

    init(appState: AppState) {
        self.appState = appState
        self._audit = ObservedObject(wrappedValue: appState.ipAudit)
        self._selectedGroup = State(initialValue: (appState.requestedIPAuditFilter ?? .all).tabGroup)
    }

    private func maskIfNeeded(_ raw: String) -> String {
        guard appState.settings.maskPublicIPs else { return raw }
        return Fmt.maskIP(raw, masked: true)
    }

    var body: some View {
        VStack(spacing: 0) {
            topSubbar
            Divider()

            ScrollViewReader { scrollProxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: DS.Space.md) {
                        if selectedGroup == .advanced || showCustomLookupBar || !audit.customTargetReport.queryInput.isEmpty {
                            CustomTargetIntelligenceCard(
                                audit: audit,
                                maskPublicIPs: appState.settings.maskPublicIPs,
                                targetInput: $customTargetInput
                            )
                            .id("custom_target_lookup_card")
                        }

                        if let nodeA = audit.pinnedBaselineNode {
                            NodeComparisonBannerCard(
                                nodeA: nodeA,
                                nodeB: audit.buildCurrentNodeSnapshot(),
                                maskPublicIPs: appState.settings.maskPublicIPs,
                                onClear: { audit.clearPinnedBaseline() }
                            )
                        }

                        switch selectedGroup {
                        case .overview:
                            heroScoreOverviewCard
                            ipPurityAndBlacklistCard
                            multiSourceWaterfallCard

                        case .privacy:
                            dnsLeakAuditCard
                            webrtcLeakAuditCard
                            natAndIPv6DualCard

                        case .unlock:
                            streamingAndAIUnlockCard
                            splitAndConnectivityMatrixCard

                        case .linkQuality:
                            ProtocolAndPortStackCard(audit: audit)
                            bufferbloatSpeedCard
                                .id("bufferbloat_card_anchor")

                        case .advanced:
                            BatchIPAuditCard(
                                audit: audit,
                                maskPublicIPs: appState.settings.maskPublicIPs,
                                onToast: { showTransientShareToast($0) }
                            )
                            VPSPrePurchaseBenchmarkCard(
                                bench: appState.vpsBenchmark,
                                preferredPhysicalBSD: appState.networkSummary.interfaceName,
                                maskPublicIPs: appState.settings.maskPublicIPs
                            )
                        }

                        // 拓展阅读 · 各项体检指标通俗解读与排查指南（随当前分组联动）
                        IPAuditKnowledgeGuideView(activeFilter: selectedGroup.knowledgeFilter)
                    }
                    .padding(DS.Space.md)
                }
                .onAppear {
                    if let reqFilter = appState.requestedIPAuditFilter {
                        selectedGroup = reqFilter.tabGroup
                        appState.requestedIPAuditFilter = nil
                    }
                    if appState.requestedScrollToBufferbloat {
                        appState.requestedScrollToBufferbloat = false
                        selectedGroup = .linkQuality
                        DispatchQueue.main.async {
                            if DS.Motion.shouldReduceMotion {
                                scrollProxy.scrollTo("bufferbloat_card_anchor", anchor: .top)
                            } else {
                                withAnimation(DS.Motion.panelTransition) {
                                    scrollProxy.scrollTo("bufferbloat_card_anchor", anchor: .top)
                                }
                            }
                        }
                    }
                    if !audit.customTargetReport.queryInput.isEmpty {
                        customTargetInput = audit.customTargetReport.queryInput
                        showCustomLookupBar = true
                        DispatchQueue.main.async {
                            if DS.Motion.shouldReduceMotion {
                                scrollProxy.scrollTo("custom_target_lookup_card", anchor: .top)
                            } else {
                                withAnimation(.spring(response: 0.34, dampingFraction: 0.84)) {
                                    scrollProxy.scrollTo("custom_target_lookup_card", anchor: .top)
                                }
                            }
                        }
                    }
                }
                .onChange(of: audit.customTargetReport.queryInput) { _, newVal in
                    if !newVal.isEmpty {
                        customTargetInput = newVal
                        showCustomLookupBar = true
                        DispatchQueue.main.async {
                            if DS.Motion.shouldReduceMotion {
                                scrollProxy.scrollTo("custom_target_lookup_card", anchor: .top)
                            } else {
                                withAnimation(.spring(response: 0.34, dampingFraction: 0.84)) {
                                    scrollProxy.scrollTo("custom_target_lookup_card", anchor: .top)
                                }
                            }
                        }
                    }
                }
                .onChange(of: appState.requestedIPAuditFilter) { _, reqFilter in
                    if let reqFilter {
                        selectedGroup = reqFilter.tabGroup
                        appState.requestedIPAuditFilter = nil
                    }
                }
                .onChange(of: appState.requestedScrollToBufferbloat) { _, shouldScroll in
                    guard shouldScroll else { return }
                    appState.requestedScrollToBufferbloat = false
                    selectedGroup = .linkQuality
                    DispatchQueue.main.async {
                        if DS.Motion.shouldReduceMotion {
                            scrollProxy.scrollTo("bufferbloat_card_anchor", anchor: .top)
                        } else {
                            withAnimation(DS.Motion.panelTransition) {
                                scrollProxy.scrollTo("bufferbloat_card_anchor", anchor: .top)
                            }
                        }
                    }
                }
            }
        }
        .onChange(of: audit.customTargetReport.queryInput) { _, newVal in
            if !newVal.isEmpty {
                customTargetInput = newVal
                showCustomLookupBar = true
            }
        }
        .onDisappear {
            audit.cancelFullAudit()
            appState.vpsBenchmark.cancelBenchmark()
        }
        // 默认静默保护隐私与热点流量：进入页面仅展示上次缓存结果或待检提示，由用户点击「一键全面体检」或命令面板显式触发扫描
    }

    private func showTransientShareToast(_ msg: String) {
        shareFeedbackToast = msg
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_600_000_000)
            if shareFeedbackToast == msg {
                shareFeedbackToast = nil
            }
        }
    }

    // MARK: - Top Control Subbar

    private var topSubbar: some View {
        let hasAnyExitIP = (audit.globalExitProfile?.ip.isEmpty == false) || (audit.directProfile?.ip.isEmpty == false)
        let isPinned = audit.pinnedBaselineNode != nil

        return HStack(spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 5) {
                    ForEach(AuditTabGroup.allCases) { item in
                        DSFilterPill(
                            title: item.rawValue,
                            isSelected: selectedGroup == item
                        ) {
                            if DS.Motion.shouldReduceMotion {
                                selectedGroup = item
                            } else {
                                withAnimation(.easeInOut(duration: 0.16)) {
                                    selectedGroup = item
                                }
                            }
                        }
                        .focusEffectDisabled()
                    }
                }
                .padding(.vertical, 2)
                .padding(.trailing, 14)
            }
            .mask(
                HStack(spacing: 0) {
                    Color.black
                    LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
                        .frame(width: 16)
                }
            )

            Divider().frame(height: 15)

            Button {
                showCustomLookupBar.toggle()
            } label: {
                HStack(spacing: 3.5) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 10, weight: .semibold))
                    Text("查任意IP")
                        .font(.system(size: 11, weight: .medium))
                }
                .foregroundStyle(showCustomLookupBar ? DS.Colors.download : .secondary)
                .padding(.horizontal, 8)
                .frame(height: 26)
                .background(
                    (showCustomLookupBar ? DS.Colors.download.opacity(0.14) : DS.Colors.subtleFill(colorScheme)),
                    in: Capsule()
                )
                .overlay(Capsule().strokeBorder(showCustomLookupBar ? DS.Colors.download.opacity(0.35) : DS.Colors.cardBorder(colorScheme), lineWidth: 0.8))
            }
            .buttonStyle(.plain)
            .fixedSize()
            .dsTooltip("输入任意 VPS IP 或域名，独立深查真伪家宽、BGP 线路与黑名单", id: "ipaudit_lookup_toggle", preferredEdge: .bottom)

            Button {
                if isPinned {
                    audit.clearPinnedBaseline()
                } else {
                    audit.pinCurrentNodeAsBaseline()
                }
            } label: {
                HStack(spacing: 3.5) {
                    Image(systemName: isPinned ? "pin.slash.fill" : "pin.fill")
                        .font(.system(size: 10, weight: .medium))
                    Text(isPinned ? "对比中" : "节点对比")
                        .font(.system(size: 11, weight: .medium))
                }
                .foregroundStyle(isPinned ? DS.Colors.upload : .secondary)
                .padding(.horizontal, 8)
                .frame(height: 26)
                .background(
                    (isPinned ? DS.Colors.upload.opacity(0.14) : DS.Colors.subtleFill(colorScheme)),
                    in: Capsule()
                )
                .overlay(Capsule().strokeBorder(isPinned ? DS.Colors.upload.opacity(0.35) : DS.Colors.cardBorder(colorScheme), lineWidth: 0.8))
            }
            .buttonStyle(.plain)
            .disabled(!hasAnyExitIP && !isPinned)
            .fixedSize()
            .dsTooltip(isPinned ? "点击取消当前钉住的基准节点 A" : "钉住当前节点体检成绩，切换另一个代理节点后复测即可横向 PK", id: "ipaudit_pin_compare", preferredEdge: .bottom)

            let shareItems: [DSAuroraMenuItem] = [
                DSAuroraMenuItem(id: "copy_png", title: "复制高清分享卡片图 (PNG)", icon: "photo.on.rectangle") {
                    if IPAuditShareExporter.copyShareCardImageToPasteboard(audit: audit, maskIPs: appState.settings.maskPublicIPs) {
                        showTransientShareToast("已复制图卡")
                    }
                },
                DSAuroraMenuItem(id: "save_png", title: "保存分享卡片图到文件…", icon: "square.and.arrow.down") {
                    IPAuditShareExporter.saveShareCardImageInteractive(audit: audit, maskIPs: appState.settings.maskPublicIPs)
                },
                DSAuroraMenuItem(id: "copy_md", title: "复制 Markdown 文本报告", icon: "doc.on.doc", isDividerBefore: true) {
                    let md = audit.exportMarkdownSummary(masked: appState.settings.maskPublicIPs)
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(md, forType: .string)
                    showTransientShareToast("已复制报告")
                }
            ]

            DSAuroraDropdownMenu(items: shareItems, width: 218, alignTrailing: true) { isOpen in
                HStack(spacing: 4) {
                    Image(systemName: shareFeedbackToast != nil ? "checkmark.circle.fill" : "square.and.arrow.up")
                        .font(.system(size: 10.5, weight: .medium))
                    Text(verbatim: shareFeedbackToast ?? "分享报告")
                        .font(.system(size: 11, weight: .medium))
                    Image(systemName: "chevron.down")
                        .font(.system(size: 7.5, weight: .bold))
                        .rotationEffect(.degrees(isOpen ? 180 : 0))
                }
                .foregroundStyle(shareFeedbackToast != nil ? DS.Colors.statusNormal : (isOpen ? DS.Glass.Accent.blue : .secondary))
                .padding(.horizontal, 8.5)
                .frame(height: 26)
                .background(
                    isOpen ? DS.Glass.Accent.blue.opacity(0.18) : DS.Colors.subtleFill(colorScheme),
                    in: Capsule()
                )
                .overlay(Capsule().strokeBorder(isOpen ? DS.Glass.Accent.blue.opacity(0.45) : DS.Colors.cardBorder(colorScheme), lineWidth: 0.8))
            }
            .fixedSize()
            .dsTooltip("导出极客风高清分享长图 (PNG) 或复制 Markdown 报告（遵循打码开关）", id: "ipaudit_share_menu", preferredEdge: .bottom)

            Button {
                appState.settings.maskPublicIPs.toggle()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: appState.settings.maskPublicIPs ? "eye.slash.fill" : "eye")
                        .font(.system(size: 10.5, weight: .medium))
                    Text(appState.settings.maskPublicIPs ? "已打码" : "IP 打码")
                        .font(.system(size: 11, weight: .medium))
                }
                .foregroundStyle(appState.settings.maskPublicIPs ? DS.Colors.download : .secondary)
                .padding(.horizontal, 8.5)
                .frame(height: 26)
                .background(DS.Colors.subtleFill(colorScheme), in: Capsule())
                .overlay(Capsule().strokeBorder(DS.Colors.cardBorder(colorScheme), lineWidth: 0.8))
            }
            .buttonStyle(.plain)
            .fixedSize()
            .accessibilityLabel(appState.settings.maskPublicIPs ? "关闭公网 IP 打码" : "开启公网 IP 打码")
            .dsTooltip("隐藏公网 IP 中间段，方便安全截图分享", id: "ipaudit_mask_toggle", preferredEdge: .bottom)

            Button {
                if audit.isRunningFullAudit {
                    audit.cancelFullAudit()
                } else {
                    audit.runFullAudit(diagnostics: appState.diagnostics)
                }
            } label: {
                HStack(spacing: 5) {
                    if audit.isRunningFullAudit {
                        Image(systemName: "stop.circle.fill")
                            .font(.system(size: 11))
                    } else {
                        Image(systemName: "bolt.shield.fill")
                            .font(.system(size: 11))
                    }
                    Text(audit.isRunningFullAudit ? "停止体检" : "一键全面体检")
                        .font(.system(size: 11.5, weight: .semibold))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 11)
                .frame(height: 26)
                .background(
                    audit.isRunningFullAudit
                        ? AnyShapeStyle(DS.Colors.statusAnomaly)
                        : AnyShapeStyle(DS.Colors.downloadGradient),
                    in: Capsule()
                )
            }
            .buttonStyle(.plain)
            .fixedSize()
        }
        .padding(.horizontal, DS.Space.md)
        .frame(height: 40)
    }

    // MARK: - Hero Score Overview Card

    private var heroScoreOverviewCard: some View {
        let reachableCount = audit.splitItems.filter(\.reachable).count
        let warningCount = audit.splitItems.filter { $0.ruleWarning != nil }.count
        let splitTested = audit.splitItems.contains { $0.latencyMs != nil || $0.exitBadge != "—" || $0.statusCode > 0 }
        let unlockedCount = audit.streamingItems.filter { $0.state == .unlocked || $0.state == .partial }.count
        let streamingTested = audit.streamingItems.contains { $0.state != .pending }
        let hasScanned = audit.aiEvaluation.isEvaluated || audit.dnsLeakReport.isCompleted || audit.webrtcReport.isCompleted || splitTested
        let score = audit.overallHealthScore
        let ringTint: Color = !hasScanned ? DS.Colors.download : (score >= 85 ? DS.Colors.statusNormal : (score >= 65 ? DS.Colors.statusNotice : DS.Colors.statusAnomaly))

        let leakTested = audit.dnsLeakReport.isCompleted || audit.webrtcReport.isCompleted
        // 仅当 DNS 与 WebRTC 均完成且均为 .normal 时才判「双通道安全」，绝不把双双超时 (.notice) 误标为绿色安全
        let leakClean = audit.dnsLeakReport.isCompleted && audit.webrtcReport.isCompleted
            && audit.dnsLeakReport.level == .normal && audit.webrtcReport.level == .normal
        let leakAnyAnomaly = audit.dnsLeakReport.level == .anomaly || audit.webrtcReport.level == .anomaly
        let natV6Tested = audit.natReport.isCompleted || audit.ipv6Report.isCompleted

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
                        Text("网络出口纯净度、防送中、流媒体与 AI 解锁、协议栈及隐私全景体检")
                            .font(.system(size: 14.5, weight: .bold))
                            .lineLimit(1)
                        if !hasScanned && !audit.isRunningFullAudit {
                            Text("点击右上角「一键全面体检」秒级扫描全站 9 大维度")
                                .font(DS.Typography.secondary)
                                .foregroundStyle(DS.Colors.download)
                                .lineLimit(1)
                        }
                    }

                    LazyVGrid(
                        columns: [
                            GridItem(.flexible(), spacing: 6, alignment: .leading),
                            GridItem(.flexible(), spacing: 6, alignment: .leading),
                            GridItem(.flexible(), spacing: 6, alignment: .leading),
                            GridItem(.flexible(), spacing: 6, alignment: .leading),
                        ],
                        alignment: .leading,
                        spacing: 5
                    ) {
                        heroMiniPill(
                            title: "黑名单",
                            value: {
                                if !audit.blacklistReport.isCompleted {
                                    return (audit.isCheckingBlacklist || audit.isCheckingIPProfile) ? "检测中…" : "待检测"
                                }
                                if audit.blacklistReport.hitCount > 0 {
                                    return "命中 \(audit.blacklistReport.hitCount) 项"
                                }
                                let cleanN = audit.blacklistReport.nodes.filter { !$0.isListed && $0.returnCode == "Clean" }.count
                                let totN = audit.blacklistReport.nodes.count
                                guard totN > 0 else { return "未核验" }
                                return cleanN == totN ? "0/\(totN) 零拉黑" : "\(cleanN)/\(totN) 未拉黑"
                            }(),
                            level: audit.blacklistReport.level,
                            isScanning: !audit.blacklistReport.isCompleted && (audit.isCheckingBlacklist || audit.isCheckingIPProfile),
                            isUntested: !audit.blacklistReport.isCompleted
                        )
                        heroMiniPill(
                            title: "送中/血统",
                            value: !audit.deepIntelReport.isCompleted
                                ? (audit.isCheckingDeepIntel ? "检测中…" : "待检测")
                                : (audit.deepIntelReport.isSentToCN
                                   ? "已送中预警"
                                   : (audit.deepIntelReport.googleMappedCountry.isEmpty
                                      ? "待核验"
                                      : (audit.deepIntelReport.lineageClass == .residentialISP ? "真家宽未送中" : "未送中"))),
                            level: audit.deepIntelReport.googleDriftLevel,
                            isScanning: !audit.deepIntelReport.isCompleted && audit.isCheckingDeepIntel,
                            isUntested: !audit.deepIntelReport.isCompleted
                        )
                        heroMiniPill(
                            title: "解锁矩阵",
                            value: !streamingTested
                                ? (audit.isCheckingStreaming ? "检测中…" : "待检测")
                                : "\(unlockedCount)/\(audit.streamingItems.count) 解锁",
                            level: unlockedCount >= 8 ? .normal : .notice,
                            isScanning: !streamingTested && audit.isCheckingStreaming,
                            isUntested: !streamingTested
                        )
                        heroMiniPill(
                            title: "协议/端口",
                            value: !audit.protocolStackReport.isCompleted
                                ? (audit.isCheckingProtocolStack ? "检测中…" : "待检测")
                                : "\(audit.protocolStackReport.http3QuicSupported ? "H3✓" : "QUIC×") · \(audit.protocolStackReport.portItems.filter(\.isOpen).count)/\(audit.protocolStackReport.portItems.count)口通",
                            level: audit.protocolStackReport.http3QuicSupported ? .normal : .notice,
                            isScanning: !audit.protocolStackReport.isCompleted && audit.isCheckingProtocolStack,
                            isUntested: !audit.protocolStackReport.isCompleted
                        )
                        heroMiniPill(
                            title: "分流矩阵",
                            value: !splitTested
                                ? (audit.isCheckingSplitMatrix ? "检测中…" : "待检测")
                                : (reachableCount == 0 ? "全部失败 (0/\(audit.splitItems.count))" : "\(reachableCount)/\(audit.splitItems.count) 可达" + (warningCount > 0 ? " · \(warningCount)提示" : "")),
                            level: reachableCount == 0 ? .anomaly : (warningCount > 0 ? .notice : .normal),
                            isScanning: !splitTested && audit.isCheckingSplitMatrix,
                            isUntested: !splitTested
                        )
                        heroMiniPill(
                            title: "防泄露",
                            value: !leakTested
                                ? (audit.isCheckingDNSLeak || audit.isCheckingWebRTC ? "检测中…" : "待检测")
                                : (leakAnyAnomaly ? "发现泄露" : (leakClean ? "双通道安全" : "待复核")),
                            level: leakAnyAnomaly ? .anomaly : (leakClean ? .normal : .notice),
                            isScanning: !leakTested && (audit.isCheckingDNSLeak || audit.isCheckingWebRTC),
                            isUntested: !leakTested
                        )
                        heroMiniPill(
                            title: "NAT / IPv6",
                            value: !natV6Tested
                                ? (audit.isCheckingNAT || audit.isCheckingIPv6 ? "检测中…" : "待检测")
                                : "\(shortNATLabel(audit.natReport.natTypeTitle)) · v6 \(audit.ipv6Report.scoreOutOfTen)/10",
                            level: audit.natReport.level,
                            isScanning: !natV6Tested && (audit.isCheckingNAT || audit.isCheckingIPv6),
                            isUntested: !natV6Tested
                        )
                        heroMiniPill(
                            title: "缓冲膨胀",
                            value: audit.bufferbloatReport.isRunning
                                ? "测速中…"
                                : (audit.bufferbloatReport.isCompleted ? "\(audit.bufferbloatReport.grade) 级" : "按需手动"),
                            level: audit.bufferbloatReport.level,
                            isScanning: audit.bufferbloatReport.isRunning,
                            isUntested: !audit.bufferbloatReport.isCompleted
                        )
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
        return "探测受限"
    }

    private func heroMiniPill(
        title: String,
        value: String,
        level: InsightLevel,
        isScanning: Bool = false,
        isUntested: Bool = false
    ) -> some View {
        let dotColor: Color = isScanning
            ? DS.Colors.download
            : (isUntested ? Color.secondary.opacity(0.42) : level.color)
        return HStack(spacing: 4.5) {
            Circle()
                .fill(dotColor)
                .frame(width: 6, height: 6)
            Text(verbatim: "\(title):")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Text(verbatim: value)
                .font(.system(size: 10.5, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(isScanning ? DS.Colors.download : (isUntested ? .secondary : .primary))
                .lineLimit(1)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3.5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DS.Colors.subtleFill(colorScheme), in: Capsule())
        .overlay(Capsule().strokeBorder(DS.Colors.cardBorder(colorScheme), lineWidth: 0.7))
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
                    .buttonStyle(.aurora)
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

                // 双 ISP 住宅鉴别 + 五段式风险光谱刻度条 + 5 源国内外地理交叉比对
                IPPurityEnhancedDossierPanel(
                    dossier: audit.enhancedDossier,
                    isChecking: audit.isCheckingEnhancedDossier,
                    maskPublicIPs: appState.settings.maskPublicIPs
                )

                // 深度血统指纹、防送中、Google 搜索风控、WARP 套娃与 BGP 上游精品线路面板
                let deep = audit.deepIntelReport
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 7) {
                        DSStatusBadge(
                            level: deep.isCompleted ? deep.lineageClass.level : .notice,
                            customText: !deep.isCompleted
                                ? (audit.isCheckingDeepIntel ? "家宽指纹：核验中…" : "家宽指纹：待检测")
                                : deep.lineageClass.rawValue
                        )

                        DSStatusBadge(
                            level: deep.isCompleted ? deep.googleDriftLevel : .notice,
                            customText: !deep.isCompleted
                                ? (audit.isCheckingDeepIntel ? "送中核验：检测中…" : "送中核验：待检测")
                                : deep.googleDriftLabel
                        )

                        DSStatusBadge(
                            level: deep.isCompleted ? deep.googleRiskLevel : .notice,
                            customText: !deep.isCompleted
                                ? (audit.isCheckingDeepIntel ? "跳盾评估：检测中…" : "Google风控：待检测")
                                : deep.googleRiskBadge
                        )

                        if deep.isWarpRelay {
                            Text(verbatim: "WARP \(deep.warpMode.uppercased()) 套娃")
                                .font(.system(size: 10, weight: .bold, design: .monospaced))
                                .foregroundStyle(DS.Colors.statusNotice)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2.5)
                                .background(DS.Colors.statusNotice.opacity(0.14), in: Capsule())
                        }

                        Spacer(minLength: 0)
                    }

                    HStack(spacing: 8) {
                        Image(systemName: "network")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(DS.Colors.download)
                        Text(verbatim: deep.isCompleted ? maskIfNeeded(deep.bgpRouteSummary) : "BGP 自治系统上游与精品线路（自动识别电信 CN2 GIA / 联通 AS9929 / 移动 CMI / NTT）")
                            .font(DS.Typography.secondary)
                            .foregroundStyle(.primary.opacity(0.88))
                            .lineLimit(1)
                        DSInfoHint(
                            text: "BGP 上游决定晚高峰跨国稳定性：CN2 GIA (AS4809)、联通精品网 (AS9929)、移动 CMIN2 (AS58807) 属于低丢包高优专线，普通 163/4837 晚高峰易拥塞。",
                            id: "ipaudit_hint_bgp"
                        )

                        Spacer(minLength: 4)

                        ForEach(deep.upstreamBadges) { badge in
                            Text(verbatim: badge.label)
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(badge.isPremiumRoute ? DS.Colors.upload : .secondary)
                                .padding(.horizontal, 6.5)
                                .padding(.vertical, 2)
                                .background((badge.isPremiumRoute ? DS.Colors.upload : Color.primary).opacity(0.12), in: Capsule())
                        }
                    }

                    if !deep.ptrHostname.isEmpty || deep.isCompleted {
                        Text(verbatim: "反向域名 (rDNS/PTR): \(deep.ptrHostname.isEmpty ? "无 PTR 记录" : maskIfNeeded(deep.ptrHostname)) · \(maskIfNeeded(deep.lineageReason))")
                            .font(DS.Typography.monoCaption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .padding(10)
                .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control + 2, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: DS.Radius.control + 2, style: .continuous)
                        .strokeBorder(DS.Colors.cardBorder(colorScheme), lineWidth: 0.8)
                )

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
                            Text(verbatim: maskIfNeeded(note))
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
                        DSInfoHint(
                            text: "欺诈风险分（0~100，越低越安全）：基础分 8，机房网段 +26、代理标记 +22、非原生广播 +14、每命中 1 个黑名单 +20。RBL/DNSBL 是全球反垃圾邮件与反爬虫共享黑名单，命中会导致 Cloudflare 频繁弹窗或 AI 账号风控。",
                            id: "ipaudit_hint_dnsbl"
                        )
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
                                let isVerifiedClean = !node.isListed && node.returnCode == "Clean"
                                let isRateLimited = !node.isListed && node.returnCode == "RateLimited"
                                let iconName: String = {
                                    if node.isListed { return "xmark.octagon.fill" }
                                    if isVerifiedClean { return "checkmark.seal.fill" }
                                    return isRateLimited ? "clock.badge.exclamationmark" : "questionmark.circle"
                                }()
                                let statusTint: Color = {
                                    if node.isListed { return DS.Colors.statusAnomaly }
                                    if isVerifiedClean { return DS.Colors.statusNormal }
                                    return DS.Colors.statusNotice
                                }()
                                let statusText: String = {
                                    if node.isListed { return "拉黑" }
                                    if isVerifiedClean { return "干净" }
                                    return isRateLimited ? "查询限流" : "待核验"
                                }()
                                HStack(spacing: 6) {
                                    Image(systemName: iconName)
                                        .font(.system(size: 11.5))
                                        .foregroundStyle(statusTint)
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
                                    Text(statusText)
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(statusTint)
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
            if rawIP.contains(".") || rawIP.contains(":") { return maskIfNeeded(rawIP) }
            if rawIP == "未开启代理" { return rawIP }
            return audit.isCheckingIPProfile ? "探测中…" : "待检测"
        }()

        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 5) {
                Text(badgeTitle)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(accent)
                DSInfoHint(
                    text: "原生 IP 指 WHOIS 注册国与实际机房落地国一致（流媒体与 AI 解锁率最高）；广播 IP 为跨国宣告租用段，部分严苛服务可能识别回原籍。",
                    id: "ipaudit_hint_native_\(badgeTitle)"
                )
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
                        Text("全球流媒体、Mac 专属服务与 AI 平台解锁实测 (16 项)")
                            .font(DS.Typography.sectionTitle)
                        Text("覆盖 Apple Intelligence、Netflix/Disney+/Prime/动画疯、YouTube 送中、ChatGPT/Claude/Gemini/Grok/Copilot 及 Steam 区服")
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
                    .buttonStyle(.aurora)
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
                        Text("多源国内外 IP 对照与 CDN 边缘节点命中")
                            .font(DS.Typography.sectionTitle)
                        Text("并发请求 6 组国内外权威接口，直观核对国内 CDN 视角、海外视角与就近边缘接入机房 (POP)")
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
                    .buttonStyle(.aurora)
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
                    .buttonStyle(.aurora)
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
        Fmt.maskIP(text, masked: appState.settings.maskPublicIPs)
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
                    .buttonStyle(.aurora)
                    .controlSize(.small)
                    .fixedSize()
                }

                if rep.isCompleted {
                    HStack(alignment: .top, spacing: 10) {
                        DSStatusBadge(level: rep.level)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(verbatim: maskIfNeeded(rep.headline))
                                .font(.system(size: 12.5, weight: .bold))
                            Text(verbatim: maskIfNeeded(rep.detail))
                                .font(DS.Typography.secondary)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer()
                        if rep.level == .anomaly {
                            Button("前往配置纯净 DNS…") {
                                appState.selectedDashboardSection = .networkControl
                            }
                            .buttonStyle(.auroraProminent)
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
                    .buttonStyle(.aurora)
                    .controlSize(.small)
                    .fixedSize()
                }

                if rep.isCompleted {
                    HStack(alignment: .top, spacing: 10) {
                        DSStatusBadge(level: rep.level)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(verbatim: maskIfNeeded(rep.headline))
                                .font(.system(size: 12.5, weight: .bold))
                            Text(verbatim: maskIfNeeded(rep.detail))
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
                            Text(verbatim: rep.webKitHostCandidates.isEmpty
                                 ? "未暴露任何内网地址"
                                 : rep.webKitHostCandidates.map { maskIfNeeded($0) }.joined(separator: ", "))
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
                        Text("突破浏览器沙盒限制：同端口多 STUN 节点行为比对诊断联机打洞等级（Switch / PS5），并综合评估 IPv6 双栈 10 分制就绪度")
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
                    .buttonStyle(.aurora)
                    .controlSize(.small)
                    .fixedSize()
                }

                HStack(alignment: .top, spacing: DS.Space.md) {
                    // 左栏：RFC 5780 NAT 类型与主机联机评级
                    let nat = audit.natReport
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 4) {
                            Text("UDP NAT 映射与联机打洞")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(DS.Colors.download)
                            DSInfoHint(
                                text: "决定主机游戏 (Switch/PS5)、语音通话与 P2P 穿透成功率：Full Cone (NAT 1) 最优可直连，Symmetric (对称型 NAT 4) 无法打洞易联机掉线。",
                                id: "ipaudit_hint_nat"
                            )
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
                                             : maskIfNeeded(ck.detail))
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
                        HStack(spacing: 5) {
                            Text("网络吞吐与 Bufferbloat 缓冲膨胀评级 (A+ ~ F)")
                                .font(DS.Typography.sectionTitle)
                            DSInfoHint(
                                text: "缓冲膨胀指下载/上传占满带宽时路由器缓存队列过长导致延迟暴涨（例如平时 20ms，满载变 300ms）。开启路由器 SQM/智能队列可根治。",
                                id: "ipaudit_hint_bloat"
                            )
                        }
                        Text("对比空载基准延迟与持续满载下载/上传期间的排队延迟增幅，精准定位大流量传输引起游戏跳 Ping 与语音卡顿的元凶")
                            .font(DS.Typography.secondary)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()

                    Toggle("绕过代理直连", isOn: $audit.bufferbloatBypassProxy)
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .font(DS.Typography.secondary)
                        .fixedSize()
                        .disabled(bb.isRunning)
                        .dsPointingHand()

                    Button {
                        let primaryBSD = appState.diagnostics.detail(for: appState.diagnostics.primaryInterfaceKind).bsdName
                        audit.runBufferbloatSpeedTest(preferredPhysicalBSD: primaryBSD)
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
                    .buttonStyle(.auroraProminent)
                    .controlSize(.small)
                    .dsPointingHand(!bb.isRunning)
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
                            let dlRate = Fmt.primaryAndSecondaryRate(bb.downloadMbps * 1_000_000.0 / 8.0, unit: dsBandwidthUnit).primary
                            let ulRate = Fmt.primaryAndSecondaryRate(bb.uploadMbps * 1_000_000.0 / 8.0, unit: dsBandwidthUnit).primary
                            bloatMetricTile(
                                title: "实测吞吐带宽",
                                mainText: "↓ \(dlRate)",
                                subText: "↑ \(ulRate)",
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
                } else if bb.isCompleted && !bb.isRunning {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(DS.Colors.statusNotice)
                        Text(verbatim: bb.phaseText.isEmpty ? bb.adviceText : "\(bb.phaseText) · \(bb.adviceText)")
                            .font(DS.Typography.secondary)
                            .foregroundStyle(.secondary)
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(DS.Colors.statusNotice.opacity(0.09), in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
                } else if !bb.isRunning {
                    HStack(spacing: 8) {
                        Image(systemName: "info.circle")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                        Text(verbatim: bb.adviceText + "（为避免后台消耗热点/宽带配额，此项仅在点击「开始缓冲膨胀测速」时运行，单次双向满载约消耗 20~25 MB 流量）")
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
