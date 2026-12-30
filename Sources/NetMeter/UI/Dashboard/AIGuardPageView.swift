import AppKit
import SwiftUI

/// AI 护航（三分区 Bento 架构：用量与额度 · 出口与诊断 · 规则与配置）
struct AIGuardPageView: View {
    enum SubTab: String, CaseIterable, Identifiable {
        case usage = "用量与额度"
        case exitAndDiagnosis = "出口与诊断"
        case rulesAndConfig = "规则与配置"

        var id: String { rawValue }

        var iconName: String {
            switch self {
            case .usage: return "chart.bar.xaxis"
            case .exitAndDiagnosis: return "shield.lefthalf.filled"
            case .rulesAndConfig: return "slider.horizontal.3"
            }
        }
    }

    let appState: AppState
    @ObservedObject private var guardSvc: AIGuardService
    @Environment(\.colorScheme) private var colorScheme
    @State private var selectedTab: SubTab = .exitAndDiagnosis
    @State private var showLogsExpanded: Bool = false
    @State private var showRepairSheet: Bool = false

    init(appState: AppState) {
        self.appState = appState
        self._guardSvc = ObservedObject(wrappedValue: appState.aiGuard)
    }

    private func maskIP(_ raw: String) -> String {
        appState.settings.maskPublicIPs ? Fmt.maskIP(raw, masked: true) : raw
    }

    var body: some View {
        VStack(spacing: 0) {
            // 顶部固定三分区分段导航 + 快捷状态摘要（与全站其他页面一致，滚动时保持置顶）
            subTabNavigationBar
                .padding(.horizontal, DS.Space.md)
                .frame(height: 44)

            Divider().opacity(0.55)

            ScrollView {
                VStack(alignment: .leading, spacing: DS.Space.md) {
                    if let danger = guardSvc.activeDangerBanner {
                        dangerAlertBanner(danger)
                    }

                    if guardSvc.clashSixPillars.legacyBackup.anyPendingRecovery {
                        backupRecoveryBanner(guardSvc.clashSixPillars.legacyBackup)
                    }

                    switch selectedTab {
                    case .usage:
                        // 分区 1：高频主屏 —— 本地 AI 用量、费用估算、缓存命中率、5 小时窗口倒计时与活跃工作区
                        AIGuardUsageOverviewView(
                            appState: appState,
                            guardSvc: guardSvc,
                            onJumpToDiagnosis: {
                                withAnimation(.easeInOut(duration: 0.18)) {
                                    selectedTab = .exitAndDiagnosis
                                }
                            }
                        )

                    case .exitAndDiagnosis:
                        // 分区 2：AI 出口强制保护（先验后放）+ 出口观测主控台 + 一键分层诊断 + 活跃进程三跳链路
                        AIGuardFailClosedCardView(
                            appState: appState,
                            guardSvc: guardSvc
                        )
                        AIExitHeroSectionView(
                            appState: appState,
                            guardSvc: guardSvc,
                            onOpenRepairSheet: { showRepairSheet = true }
                        )
                        AIGuardDiagnosisSectionView(appState: appState, guardSvc: guardSvc)
                        AIActiveConnectionsSectionView(appState: appState, guardSvc: guardSvc)

                    case .rulesAndConfig:
                        // 分区 3：六维防漏评估 + Clash/CLI 规则工具箱 + 本地推理监听 + 保护记录
                        AIConfigAndBypassSectionView(appState: appState, guardSvc: guardSvc)
                        AIToolsAndExportSectionView(appState: appState, guardSvc: guardSvc)
                        if !guardSvc.shieldLogs.isEmpty {
                            collapsibleLogsCard
                        }
                    }
                }
                .padding(DS.Space.md)
            }
        }
        .sheet(isPresented: $showRepairSheet) {
            AIRepairChecklistSheet(appState: appState, guardSvc: guardSvc)
        }
        .onAppear {
            appState.onAIGuardPageVisibilityChanged(true)
        }
        .onDisappear {
            appState.onAIGuardPageVisibilityChanged(false)
        }
    }

    private var subTabNavigationBar: some View {
        HStack(spacing: DS.Space.sm) {
            HStack(spacing: 3) {
                ForEach(SubTab.allCases) { tab in
                    let isSelected = selectedTab == tab
                    Button {
                        withAnimation(.easeInOut(duration: 0.16)) {
                            selectedTab = tab
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: tab.iconName)
                                .font(.system(size: 11, weight: .semibold))
                            Text(tab.rawValue)
                                .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
                            if tab == .exitAndDiagnosis && (guardSvc.activeDangerBanner != nil || guardSvc.diagnosis.recoveryWatch != nil) {
                                Circle()
                                    .fill(guardSvc.activeDangerBanner != nil ? DS.Colors.statusAnomaly : DS.Colors.download)
                                    .frame(width: 6, height: 6)
                            }
                            if tab == .rulesAndConfig && !guardSvc.repairPlanItems.isEmpty {
                                Text(verbatim: "\(guardSvc.repairPlanItems.count)")
                                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                                    .monospacedDigit()
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(DS.Colors.statusNotice.opacity(0.22), in: Capsule())
                                    .foregroundStyle(DS.Colors.statusNotice)
                            }
                        }
                        .padding(.horizontal, 11)
                        .padding(.vertical, 5.5)
                        .background(
                            isSelected ? (colorScheme == .dark ? Color.white.opacity(0.13) : Color.black.opacity(0.08)) : Color.clear,
                            in: Capsule()
                        )
                        .foregroundStyle(isSelected ? Color.primary : .secondary)
                    }
                    .buttonStyle(.plain)
                    .dsPointingHand()
                }
            }
            .padding(2.5)
            .background(DS.Colors.subtleFill(colorScheme), in: Capsule())
            .overlay(
                Capsule().strokeBorder(DS.Colors.cardBorder(colorScheme).opacity(0.7), lineWidth: 0.65)
            )

            Spacer()

            // 右侧常驻快捷出口状态药丸（与主卡共用统一判定口径：同时校验 Claude + ChatGPT 且真实风险不被防漏提示覆盖）
            let c = guardSvc.splitExitComparison.claudeWeb
            let o = guardSvc.splitExitComparison.openAIChatGPT
            let hasRealDanger: Bool = {
                guard let msg = guardSvc.activeDangerBanner else { return false }
                return !msg.hasPrefix("换节点防漏保护开启中")
            }()
            let isNetblocked = guardSvc.cliNetblockStatus.isNetblocked
            let isStale = c.state == .staleAfterNetworkChange || o.state == .staleAfterNetworkChange
            let bothOverseas = (c.state == .observedOverseas && o.state == .observedOverseas)
            let pillTint: Color = {
                if hasRealDanger { return DS.Colors.statusAnomaly }
                if isNetblocked || isStale || !bothOverseas { return DS.Colors.statusNotice }
                return DS.Colors.statusNormal
            }()
            let pillText: String = {
                if hasRealDanger { return "出口存在风险" }
                if isNetblocked { return "防漏拦截中" }
                if isStale { return "网络已变 · 待复测" }
                if bothOverseas {
                    let region = c.countryCode == o.countryCode ? c.countryCode : "\(c.countryCode)/\(o.countryCode)"
                    return "AI 出口正常 (\(region))"
                }
                return "部分目标待核验"
            }()
            Button {
                withAnimation(.easeInOut(duration: 0.18)) {
                    selectedTab = .exitAndDiagnosis
                }
            } label: {
                HStack(spacing: 5) {
                    Circle()
                        .fill(pillTint)
                        .frame(width: 7, height: 7)
                    Text(verbatim: pillText)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(hasRealDanger ? DS.Colors.statusAnomaly : .secondary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(DS.Colors.subtleFill(colorScheme), in: Capsule())
                .overlay(Capsule().strokeBorder(hasRealDanger ? DS.Colors.statusAnomaly.opacity(0.45) : DS.Colors.cardBorder(colorScheme), lineWidth: 0.8))
            }
            .buttonStyle(.plain)
            .dsPointingHand()
        }
    }

    private func dangerAlertBanner(_ message: String) -> some View {
        let isNetblockNotice = message.hasPrefix("换节点防漏保护开启中")
        let tint = isNetblockNotice ? DS.Colors.statusNotice : DS.Colors.statusAnomaly

        return HStack(spacing: DS.Space.sm) {
            Image(systemName: isNetblockNotice ? "lock.shield.fill" : "exclamationmark.triangle.fill")
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(tint)

            VStack(alignment: .leading, spacing: 2) {
                Text(isNetblockNotice ? "换节点防漏保护已开启（临时拦截终端 Claude 外发）" : "检测到出口或旁路风险")
                    .font(.system(size: 12.5, weight: .bold))
                    .foregroundStyle(tint)
                Text(verbatim: maskIP(message))
                    .font(DS.Typography.secondary)
                    .foregroundStyle(.primary.opacity(0.9))
            }

            Spacer()

            if isNetblockNotice {
                Button("关闭防漏拦截并恢复连接") {
                    guardSvc.toggleCLINetblock()
                }
                .buttonStyle(.auroraProminent)
                .tint(DS.Colors.statusNotice)
                .controlSize(.small)
                .disabled(guardSvc.cliNetblockStatus.isBusy)
                .fixedSize()
            } else {
                if !guardSvc.repairPlanItems.isEmpty {
                    Button("查看配置建议 (\(guardSvc.repairPlanItems.count))") {
                        showRepairSheet = true
                    }
                    .buttonStyle(.auroraProminent)
                    .controlSize(.small)
                    .fixedSize()
                }

                Button("重新检查出口") {
                    appState.runAIGuardExitCheckNow()
                }
                .buttonStyle(.aurora)
                .controlSize(.small)
                .fixedSize()
            }
        }
        .padding(DS.Space.md)
        .background(tint.opacity(0.11), in: RoundedRectangle(cornerRadius: DS.Radius.card, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: DS.Radius.card, style: .continuous)
                .strokeBorder(tint.opacity(0.40), lineWidth: 1)
        )
    }

    private func backupRecoveryBanner(_ legacy: LegacyNetMeterBackupState) -> some View {
        HStack(spacing: DS.Space.sm) {
            Image(systemName: "arrow.uturn.backward.circle.fill")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(DS.Colors.download)

            VStack(alignment: .leading, spacing: 2) {
                Text("存在可一键还原的配置备份")
                    .font(.system(size: 12, weight: .bold))
                Text(verbatim: "\(legacy.summaryText)。若您希望恢复修改前的原始配置，可随时点击右侧按钮还原。")
                    .font(DS.Typography.secondary)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            if legacy.hasClaudeSettingsBackup {
                Button("还原 ~/.claude 备份") {
                    guardSvc.restoreClaudeCLIBackup()
                }
                .buttonStyle(.aurora)
                .controlSize(.small)
                .fixedSize()
            }

            if legacy.hasClashNetblockMarker || legacy.hasClashBackupFiles {
                Button("还原 Clash 配置备份") {
                    guardSvc.cleanLegacyModifications()
                }
                .buttonStyle(.aurora)
                .controlSize(.small)
                .fixedSize()
            }
        }
        .padding(DS.Space.md)
        .background(DS.Colors.download.opacity(0.08), in: RoundedRectangle(cornerRadius: DS.Radius.card, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: DS.Radius.card, style: .continuous)
                .strokeBorder(DS.Colors.download.opacity(0.28), lineWidth: 0.9)
        )
    }

    private var collapsibleLogsCard: some View {
        DSCard(padding: DS.Space.md) {
            VStack(alignment: .leading, spacing: DS.Space.sm) {
                Button {
                    showLogsExpanded.toggle()
                } label: {
                    HStack {
                        Text(verbatim: "保护与操作记录 (\(guardSvc.shieldLogs.count))")
                            .font(DS.Typography.sectionTitle)
                            .foregroundStyle(.primary)
                        Spacer()
                        Image(systemName: showLogsExpanded ? "chevron.up" : "chevron.down")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .dsPointingHand()

                if showLogsExpanded {
                    ScrollView(.vertical, showsIndicators: guardSvc.shieldLogs.count > 6) {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(guardSvc.shieldLogs) { log in
                                HStack(alignment: .top, spacing: 8) {
                                    Text(verbatim: Fmt.timeHMSFormatter.string(from: log.timestamp))
                                        .font(DS.Typography.monoCaption)
                                        .monospacedDigit()
                                        .foregroundStyle(.tertiary)
                                        .frame(width: 64, alignment: .leading)
                                    DSStatusBadge(level: log.level)
                                    VStack(alignment: .leading, spacing: 1.5) {
                                        Text(verbatim: maskIP(log.title))
                                            .font(.system(size: 11.5, weight: .semibold))
                                        Text(verbatim: maskIP(log.detail))
                                            .font(DS.Typography.secondary)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                }
                                .padding(.vertical, 2.5)
                            }
                        }
                    }
                    .frame(maxHeight: 240)
                }
            }
        }
    }
}

// MARK: - Section 1: AI 出口保护主控台 + 四路独立出口实测对照

private struct AIExitHeroSectionView: View {
    let appState: AppState
    @ObservedObject var guardSvc: AIGuardService
    let onOpenRepairSheet: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @State private var copiedLaneKey: String? = nil
    @State private var showNetblockConfirmPopover: Bool = false

    private func maskIP(_ raw: String) -> String {
        appState.settings.maskPublicIPs ? Fmt.maskIP(raw, masked: true) : raw
    }

    private func copyRawIP(_ ip: String, key: String) {
        guard !ip.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(ip, forType: .string)
        copiedLaneKey = key
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_300_000_000)
            if copiedLaneKey == key { copiedLaneKey = nil }
        }
    }

    private var candidateBenchmarkIP: String {
        let claude = guardSvc.splitExitComparison.claudeWeb
        if claude.state == .observedOverseas, !claude.ip.isEmpty { return claude.ip }
        let openai = guardSvc.splitExitComparison.openAIChatGPT
        if openai.state == .observedOverseas, !openai.ip.isEmpty { return openai.ip }
        return ""
    }

    private var overallStatusBadge: (level: InsightLevel, text: String) {
        if let msg = guardSvc.activeDangerBanner, !msg.hasPrefix("换节点防漏保护开启中") {
            return (.anomaly, "发现风险")
        }
        if guardSvc.cliNetblockStatus.isNetblocked {
            return (.notice, "换节点防漏拦截中")
        }
        if guardSvc.pauseUntilDate != nil {
            return (.notice, String(format: "免打扰 %02d:%02d", guardSvc.pauseRemainingSeconds / 60, guardSvc.pauseRemainingSeconds % 60))
        }
        if guardSvc.isVerifyingAIRoute {
            return (.notice, "正在检测出口…")
        }
        let c = guardSvc.splitExitComparison.claudeWeb
        let o = guardSvc.splitExitComparison.openAIChatGPT
        if c.state == .staleAfterNetworkChange || o.state == .staleAfterNetworkChange {
            return (.notice, "网络已变 · 待复测")
        }
        if c.state == .observedOverseas && o.state == .observedOverseas {
            return (.normal, "海外出口正常")
        }
        if c.isReady || o.isReady {
            return (.notice, "部分目标待确认")
        }
        return (.notice, "准备检测")
    }

    var body: some View {
        let split = guardSvc.splitExitComparison
        let badge = overallStatusBadge

        VStack(alignment: .leading, spacing: DS.Space.sm) {
            DSCard(padding: DS.Space.md) {
                VStack(alignment: .leading, spacing: DS.Space.md) {
                    HStack(alignment: .center, spacing: DS.Space.md) {
                        ZStack {
                            Circle()
                                .fill(badge.level.color.opacity(0.14))
                                .frame(width: 42, height: 42)
                            Image(systemName: "shield.lefthalf.filled")
                                .font(.system(size: 19, weight: .bold))
                                .foregroundStyle(badge.level.color)
                        }

                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 7) {
                                Text("AI 出口保护")
                                    .font(.system(size: 15, weight: .bold))
                                    .lineLimit(1)
                                DSStatusBadge(level: badge.level, customText: badge.text)
                                    .monospacedDigit()
                                DSInfoHint(
                                    text: "核验本机访问国内、海外及 Claude / ChatGPT 时的真实出口与旁路状态；切换代理节点前可开启「换节点防漏保护」在 Mihomo 内核层临时阻断终端连接，防止闪断期间直连暴露。",
                                    id: "aiguard_honest_scope_hint"
                                )
                            }
                            Text(verbatim: guardSvc.lastObservationStatusText)
                                .font(DS.Typography.secondary)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }

                        Spacer(minLength: 8)

                        DSAdaptiveGlassContainer(spacing: DS.Space.xs) {
                            HStack(spacing: DS.Space.xs) {
                                Button {
                                    appState.runAIGuardExitCheckNow()
                                } label: {
                                    HStack(spacing: 4) {
                                        if guardSvc.isVerifyingAIRoute && !guardSvc.isRunningFullCheckup {
                                            ProgressView().controlSize(.small)
                                        } else {
                                            Image(systemName: "location.magnifyingglass")
                                                .font(.system(size: 11.5, weight: .semibold))
                                        }
                                        Text("检查出口")
                                            .font(.system(size: 12, weight: .bold))
                                    }
                                }
                                .dsAdaptiveGlassButton(prominent: true, tint: DS.Colors.download)
                                .controlSize(.regular)
                                .disabled(guardSvc.isVerifyingAIRoute)
                                .fixedSize()
                                .dsPointingHand(!guardSvc.isVerifyingAIRoute)
                                .dsTooltip("重新核验国内参考、通用海外、Claude、ChatGPT 四路出口与本机 STUN 状态", id: "aiguard_btn_check_exit", preferredEdge: .bottom)

                                Button {
                                    appState.runFullAIGuardCheckupNow()
                                } label: {
                                    HStack(spacing: 4) {
                                        if guardSvc.isRunningFullCheckup {
                                            ProgressView().controlSize(.small)
                                        } else {
                                            Image(systemName: "stethoscope")
                                                .font(.system(size: 11, weight: .semibold))
                                        }
                                        Text("全面检测")
                                            .font(.system(size: 11.5, weight: .medium))
                                    }
                                }
                                .dsAdaptiveGlassButton(prominent: false)
                                .controlSize(.regular)
                                .disabled(guardSvc.isRunningFullCheckup)
                                .fixedSize()
                                .dsPointingHand(!guardSvc.isRunningFullCheckup)
                                .dsTooltip("一并执行四路出口核验、本地环境与规则检查、五大官方接口首包测速及本地监听检查", id: "aiguard_btn_full_check", preferredEdge: .bottom)
                            }
                        }
                    }

                    Divider().opacity(0.55)

                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: DS.Space.md) {
                            leftReminderControls
                            Spacer(minLength: 8)
                            rightProtectionButtons
                        }

                        VStack(alignment: .leading, spacing: 8) {
                            leftReminderControls
                            rightProtectionButtons
                        }
                    }

                    if !split.standbyLocalProxyHint.isEmpty {
                        HStack(spacing: 6) {
                            Image(systemName: "info.circle.fill")
                                .font(.system(size: 11.5))
                                .foregroundStyle(DS.Colors.statusNotice)
                            Text(verbatim: split.standbyLocalProxyHint)
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(DS.Colors.statusNotice.opacity(0.10), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                }
            }

            // 四路独立实测对照条（单卡四联 + 1px 细竖线，与「用量与额度」汇总条视觉统一）
            DSCard(padding: 0) {
                HStack(spacing: 0) {
                    exitLaneCard(
                        laneKey: "cn_ref",
                        title: "国内网站出口",
                        targetNote: "api.bilibili.com / 4.ipw.cn",
                        lane: split.chinaDirect,
                        highlightBorder: false
                    )
                    exitLaneHairline
                    exitLaneCard(
                        laneKey: "cf_ref",
                        title: "常规海外出口",
                        targetNote: "1.1.1.1/cdn-cgi/trace",
                        lane: split.cloudflareGlobal,
                        highlightBorder: false
                    )
                    exitLaneHairline
                    exitLaneCard(
                        laneKey: "claude_web",
                        title: "Claude 实测出口",
                        targetNote: "claude.ai/cdn-cgi/trace",
                        lane: split.claudeWeb,
                        highlightBorder: true
                    )
                    exitLaneHairline
                    exitLaneCard(
                        laneKey: "openai_web",
                        title: "ChatGPT 实测出口",
                        targetNote: "chatgpt.com/cdn-cgi/trace",
                        lane: split.openAIChatGPT,
                        highlightBorder: true
                    )
                }
            }
        }
    }

    private var leftReminderControls: some View {
        HStack(spacing: DS.Space.md) {
            Toggle("异常自动提醒", isOn: $guardSvc.isShieldEnabled)
                .toggleStyle(.switch)
                .controlSize(.small)
                .font(.system(size: 12, weight: .semibold))
                .fixedSize()

            if guardSvc.isShieldEnabled && guardSvc.notificationAuthDenied {
                Text("⚠️ 系统通知未授权")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(DS.Colors.statusNotice)
                    .fixedSize()
            }

            Toggle("节点/网络变动自动复测", isOn: $guardSvc.autoReprobeOnNetworkChange)
                .toggleStyle(.checkbox)
                .font(DS.Typography.secondaryMedium)
                .fixedSize()
                .dsTooltip("默认开启：检测到代理节点切换、系统代理变动、订阅刷新或网络路由切换时自动重新核验四路出口", id: "aiguard_optin_reprobe", preferredEdge: .bottom)
        }
    }

    private var rightProtectionButtons: some View {
        HStack(spacing: DS.Space.xs) {
            // 1. 换节点防漏保护（Mihomo 内核级 PROCESS-NAME 临时断流闸门，点击先看影响说明再确认）
            if guardSvc.cliNetblockStatus.isSupportedClientFound || guardSvc.cliNetblockStatus.isNetblocked {
                Button {
                    showNetblockConfirmPopover = true
                } label: {
                    HStack(spacing: 4) {
                        if guardSvc.cliNetblockStatus.isBusy {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: guardSvc.cliNetblockStatus.isNetblocked ? "lock.shield.fill" : "shield.lefthalf.filled.badge.checkmark")
                                .font(.system(size: 10.5, weight: .semibold))
                        }
                        Text(guardSvc.cliNetblockStatus.isNetblocked ? "已开启换节点拦截…" : "换节点防漏保护…")
                            .font(.system(size: 11, weight: .semibold))
                    }
                }
                .buttonStyle(.auroraProminent)
                .tint(guardSvc.cliNetblockStatus.isNetblocked ? DS.Colors.statusNotice : DS.Colors.download.opacity(0.85))
                .controlSize(.small)
                .fixedSize()
                .dsPointingHand()
                .popover(isPresented: $showNetblockConfirmPopover, arrowEdge: .bottom) {
                    cliNetblockImpactPopover
                }
            }

            // 2. 配置建议弹窗（预览影响与备份路径，支持仅复制片段或勾选应用）
            Button {
                onOpenRepairSheet()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "lightbulb.fill")
                        .font(.system(size: 10.5))
                    Text(guardSvc.repairPlanItems.isEmpty ? "配置建议" : "配置建议 (\(guardSvc.repairPlanItems.count))")
                        .font(.system(size: 11, weight: .semibold))
                }
            }
            .buttonStyle(.aurora)
            .tint(guardSvc.repairPlanItems.isEmpty ? .secondary : DS.Colors.download)
            .controlSize(.small)
            .fixedSize()
            .dsPointingHand()

            // 3. 记住当前出口 IP 基准
            if guardSvc.isStickyIPLocked {
                HStack(spacing: 5) {
                    Image(systemName: "pin.fill")
                        .font(.system(size: 9.5))
                        .foregroundStyle(DS.Colors.upload)
                    Text(verbatim: "基准: \(maskIP(guardSvc.lockedStickyIP))")
                        .font(DS.Typography.monoCaption)
                        .monospacedDigit()
                    Button("取消") {
                        guardSvc.unlockStickyIP()
                    }
                    .buttonStyle(.aurora)
                    .controlSize(.mini)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(DS.Colors.upload.opacity(0.12), in: Capsule())
                .fixedSize()
            } else {
                let candidate = candidateBenchmarkIP
                Button {
                    guardSvc.lockCurrentExitIP(candidate)
                } label: {
                    Label("记住当前出口 IP", systemImage: "pin")
                        .font(.system(size: 11, weight: .medium))
                }
                .buttonStyle(.aurora)
                .controlSize(.small)
                .disabled(candidate.isEmpty)
                .fixedSize()
                .dsTooltip("记录当前实测正常的海外出口 IP；后续若节点漂移至其他 IP 将发出提醒（不修改外部文件）", id: "aiguard_pin_benchmark", preferredEdge: .bottom)
            }

            // 4. 免打扰窗口
            if guardSvc.pauseUntilDate != nil {
                Button {
                    guardSvc.resumeFromPause()
                } label: {
                    DSAuroraActionButtonLabel(title: "结束免打扰", icon: "bell", prominent: true)
                }
                .buttonStyle(.plain)
                .dsPointingHand()
                .fixedSize()
            } else {
                DSAuroraDropdownMenu(
                    items: [
                        DSAuroraMenuItem(id: "pause_5", title: "免打扰 5 分钟") { guardSvc.pauseShield(minutes: 5) },
                        DSAuroraMenuItem(id: "pause_15", title: "免打扰 15 分钟") { guardSvc.pauseShield(minutes: 15) },
                        DSAuroraMenuItem(id: "pause_30", title: "免打扰 30 分钟") { guardSvc.pauseShield(minutes: 30) }
                    ],
                    width: 156,
                    alignTrailing: true
                ) { isOpen in
                    DSAuroraDropdownTrigger(title: "免打扰窗口", icon: "clock", isOpen: isOpen)
                }
                .fixedSize()
            }
        }
    }

    private var cliNetblockImpactPopover: some View {
        let isBlocked = guardSvc.cliNetblockStatus.isNetblocked
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: isBlocked ? "lock.open.fill" : "lock.shield.fill")
                    .foregroundStyle(isBlocked ? DS.Colors.statusNormal : DS.Colors.statusNotice)
                Text(isBlocked ? "关闭换节点防漏拦截？" : "开启换节点防漏保护？")
                    .font(.system(size: 13, weight: .bold))
            }

            VStack(alignment: .leading, spacing: 5) {
                Text(isBlocked
                     ? "• 将从本地 Mihomo 配置移除临时 REJECT 规则并热重载恢复 Claude CLI 正常联网。"
                     : "• 准备切换代理节点或刷新订阅前开启：将在 Mihomo 顶部临时置顶 PROCESS-NAME,claude,REJECT，并断开当前活跃连接。")
                    .font(.system(size: 11.5))
                Text("• 影响范围：仅临时阻断终端 Claude CLI 外发请求，不影响浏览器、其他应用或系统网络。")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Text("• 安全保障：写入前自动校验并生成 .netmeter.bak 备份，若热重载异常自动回滚原配置。")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }

            HStack {
                Spacer()
                Button("取消") {
                    showNetblockConfirmPopover = false
                }
                .buttonStyle(.aurora)
                .controlSize(.small)

                Button(isBlocked ? "确认关闭并恢复联网" : "确认开启临时拦截") {
                    showNetblockConfirmPopover = false
                    guardSvc.toggleCLINetblock()
                }
                .buttonStyle(.auroraProminent)
                .tint(isBlocked ? DS.Colors.statusNormal : DS.Colors.statusNotice)
                .controlSize(.small)
            }
        }
        .padding(14)
        .frame(width: 360)
    }

    private func exitLaneCard(
        laneKey: String,
        title: String,
        targetNote: String,
        lane: AISplitExitLaneResult,
        highlightBorder: Bool
    ) -> some View {
        let shownIP: String = {
            if lane.state == .checking { return "检测中…" }
            if lane.ip.isEmpty { return lane.isReady ? "未测得出口" : "准备检测…" }
            return maskIP(lane.ip)
        }()
        let isCopied = copiedLaneKey == laneKey
        let copyTooltipText = appState.settings.maskPublicIPs ? "复制原始未打码 IP" : "复制出口 IP"

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                Text(verbatim: title)
                    .font(.system(size: 11.5, weight: .bold))
                    .foregroundStyle(highlightBorder ? DS.Colors.download : .primary)
                    .lineLimit(1)
                Spacer(minLength: 2)
                DSStatusBadge(level: lane.level, customText: lane.statusTag)
            }

            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(verbatim: shownIP)
                    .font(.system(size: 13.5, weight: .heavy, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(lane.level == .anomaly && lane.isReady ? DS.Colors.statusAnomaly : (lane.ip.isEmpty ? .secondary : .primary))
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)

                if !lane.ip.isEmpty {
                    Button {
                        copyRawIP(lane.ip, key: laneKey)
                    } label: {
                        Image(systemName: isCopied ? "checkmark.circle.fill" : "doc.on.doc")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(isCopied ? DS.Colors.statusNormal : .secondary)
                    }
                    .buttonStyle(.plain)
                    .dsPointingHand()
                    .dsTooltip(isCopied ? "已复制" : copyTooltipText, id: "copy_\(laneKey)")
                }

                Spacer(minLength: 2)

                if let ms = lane.rttMs {
                    Text(String(format: "%.0f ms", ms))
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }

            Text(verbatim: lane.coloOrISP.isEmpty ? lane.locationLabel : "\(lane.locationLabel) · \(lane.coloOrISP)")
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                .lineLimit(1)

            Text(verbatim: "实测目标: \(targetNote)")
                .font(.system(size: 9.5, design: .monospaced))
                .foregroundStyle(.tertiary)
                .lineLimit(1)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, minHeight: 96, alignment: .topLeading)
    }

    private var exitLaneHairline: some View {
        Rectangle()
            .fill(colorScheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.08))
            .frame(width: 1)
            .padding(.vertical, 12)
    }
}

// MARK: - Section 2: AI 进程三跳动态链路透视（同名多实例自动合并为 1 行）

private struct AIActiveConnectionsSectionView: View {
    let appState: AppState
    @ObservedObject var guardSvc: AIGuardService
    @Environment(\.colorScheme) private var colorScheme

    private func maskIP(_ raw: String) -> String {
        appState.settings.maskPublicIPs ? Fmt.maskIP(raw, masked: true) : raw
    }

    private var todayAIAppsTraffic: [AppUsageRow] {
        let keywords = [
            "claude", "chatgpt", "codex", "cursor", "windsurf", "antigravity", "agy",
            "gemini", "grok", "opencode", "deepseek", "copilot", "trae", "kiro", "qoder",
            "aider", "cline", "cherry", "chatbox", "ollama", "lm studio", "perplexity",
            "poe", "openai", "anthropic"
        ]
        return appState.allTodayRealApps.filter { row in
            let hay = "\(row.process) \(row.displayName) \(row.bundleId)".lowercased()
            return keywords.contains { hay.contains($0) }
        }
    }

    var body: some View {
        let aiApps = todayAIAppsTraffic
        let todayUp = aiApps.reduce(UInt64(0)) { $0 &+ $1.wanUp }
        let todayDown = aiApps.reduce(UInt64(0)) { $0 &+ $1.wanDown }
        let sampleNote: String = {
            if let t = guardSvc.lastProcessSampleTime {
                return "仅在本页可见时低频采样（最近采样 \(Fmt.timeHMSFormatter.string(from: t))）· 同应用多终端实例已自动合并显示"
            }
            return "仅在本页可见时低频采样，关闭页面后后台零扫描开销"
        }()

        DSCard(padding: DS.Space.md) {
            VStack(alignment: .leading, spacing: DS.Space.md) {
                HStack {
                    Image(systemName: "point.3.connected.trianglepath.dotted")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(DS.Colors.download)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 5) {
                            Text("活跃 AI 客户端出海路径")
                                .font(DS.Typography.sectionTitle)
                            DSInfoHint(
                                text: "按进程实时追踪本机 AI 应用的网络走向，展示「本机进程 → 本地代理通道（TUN / 代理端口 / 直连）→ 实际出海出口」，帮助发现是否有部分连接绕过代理直连。",
                                id: "aiguard_hint_conn_obs"
                            )
                        }
                        Text(verbatim: sampleNote)
                            .font(DS.Typography.secondary)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()

                    Button {
                        appState.refreshAIGuardNow(forceProcessRefresh: true)
                    } label: {
                        Label("刷新链路", systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(.aurora)
                    .controlSize(.small)
                    .fixedSize()
                    .dsPointingHand()
                }

                if guardSvc.watchedProcesses.isEmpty {
                    Text("当前未检测到运行中的 AI 客户端或命令行工具。")
                        .font(DS.Typography.secondary)
                        .foregroundStyle(.secondary)
                        .padding(11)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control + 1, style: .continuous))
                } else {
                    VStack(spacing: 7) {
                        HStack(spacing: 12) {
                            Text("AI 客户端")
                                .frame(width: 235, alignment: .leading)
                            Text("转发路径：本机进程 → 本地代理通道 → 实际出海出口")
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Text("实时速率")
                                .frame(width: 82, alignment: .trailing)
                        }
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.tertiary)
                        .padding(.horizontal, 11)

                        ForEach(guardSvc.watchedProcesses) { item in
                            processThreeHopRow(item)
                        }
                    }
                }

                if !aiApps.isEmpty {
                    Divider().opacity(0.5)
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(verbatim: "今日 AI 应用流量统计（上传 \(Fmt.bytes(todayUp)) · 下载 \(Fmt.bytes(todayDown))）")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.secondary)
                            Spacer()
                        }

                        LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 7) {
                            ForEach(aiApps.prefix(12)) { app in
                                HStack(spacing: 8) {
                                    VStack(alignment: .leading, spacing: 1.5) {
                                        Text(verbatim: app.displayName.replacingOccurrences(of: ".exe", with: ""))
                                            .font(.system(size: 11.5, weight: .semibold))
                                            .lineLimit(1)
                                        Text(verbatim: app.isProxiedEstimate ? "经代理归因" : "直接统计")
                                            .font(.system(size: 9.5))
                                            .foregroundStyle(.tertiary)
                                    }
                                    Spacer(minLength: 4)
                                    VStack(alignment: .trailing, spacing: 1.5) {
                                        Text(verbatim: "↑ \(Fmt.bytes(app.wanUp))")
                                            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                            .monospacedDigit()
                                            .foregroundStyle(DS.Colors.upload)
                                        Text(verbatim: "↓ \(Fmt.bytes(app.wanDown))")
                                            .font(.system(size: 10.5, design: .monospaced))
                                            .monospacedDigit()
                                            .foregroundStyle(DS.Colors.download)
                                    }
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 7)
                                .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
                            }
                        }
                    }
                }
            }
        }
    }

    private func processThreeHopRow(_ item: AIWatchedProcessItem) -> some View {
        let isRisk = !item.isLocalInferenceProduct && (item.hasSplitTelemetryLeak || !item.relayHop.isSafeForOverseasAI)
        let hopTint: Color = isRisk ? DS.Colors.statusAnomaly : (item.relayHop == .standby ? .secondary : DS.Colors.download)
        let instanceText = item.instanceCount > 1 ? "共 \(item.instanceCount) 个实例" : "PID \(item.pid)"

        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(verbatim: item.displayName)
                        .font(.system(size: 12.5, weight: .bold))
                        .lineLimit(1)
                    if item.hasSplitTelemetryLeak {
                        Text("混合路径泄露")
                            .font(.system(size: 9.5, weight: .bold))
                            .foregroundStyle(DS.Colors.statusAnomaly)
                            .padding(.horizontal, 5.5)
                            .padding(.vertical, 1.5)
                            .background(DS.Colors.statusAnomaly.opacity(0.15), in: Capsule())
                    }
                }
                Text(verbatim: "\(item.roleTag) · \(instanceText) · \(item.activeSocketCount) 活动连接")
                    .font(DS.Typography.monoCaption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(width: 235, alignment: .leading)

            // 三跳可视化胶囊：[进程] → [中继跳点] → [实测出口状态]
            HStack(spacing: 6) {
                Text(verbatim: item.rawProcess)
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(.primary.opacity(0.85))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2.5)
                    .background(Color.primary.opacity(0.06), in: Capsule())
                    .lineLimit(1)

                Image(systemName: "arrow.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.tertiary)

                Text(verbatim: item.relayHop.badgeText)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(hopTint)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2.5)
                    .background(hopTint.opacity(0.13), in: Capsule())
                    .lineLimit(1)
                    .dsTooltip(item.relayHop.technicalDetail, id: "hop_detail_\(item.id)")

                Image(systemName: "arrow.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.tertiary)

                Text(verbatim: maskIP(item.exitBadge))
                    .font(.system(size: 11, weight: isRisk ? .semibold : .regular))
                    .foregroundStyle(isRisk ? DS.Colors.statusAnomaly : .secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if item.upRate > 1 || item.downRate > 1 {
                VStack(alignment: .trailing, spacing: 1) {
                    Text(verbatim: "↑ \(Fmt.menuRate(item.upRate))")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(DS.Colors.upload)
                    Text(verbatim: "↓ \(Fmt.menuRate(item.downRate))")
                        .font(.system(size: 10, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(DS.Colors.download)
                }
                .frame(width: 82, alignment: .trailing)
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 8.5)
        .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control + 1, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: DS.Radius.control + 1, style: .continuous)
                .strokeBorder(isRisk ? DS.Colors.statusAnomaly.opacity(0.42) : DS.Colors.cardBorder(colorScheme), lineWidth: 0.8)
        )
    }
}

// MARK: - Section 3: 账号环境与防漏综合评估（100 分六维 + CLI 与 Clash 规则细项）

private struct AIConfigAndBypassSectionView: View {
    let appState: AppState
    @ObservedObject var guardSvc: AIGuardService
    @Environment(\.colorScheme) private var colorScheme

    private func maskIP(_ raw: String) -> String {
        appState.settings.maskPublicIPs ? Fmt.maskIP(raw, masked: true) : raw
    }

    var body: some View {
        let radar = guardSvc.fingerprintRadar
        let cli = guardSvc.claudeDeepAudit
        let clash = guardSvc.clashSixPillars

        DSCard(padding: DS.Space.md) {
            VStack(alignment: .leading, spacing: DS.Space.md) {
                HStack(alignment: .center, spacing: DS.Space.sm) {
                    Image(systemName: "shield.checkered")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(radar.level.color)

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 7) {
                            Text("账号环境与防漏综合评估")
                                .font(DS.Typography.sectionTitle)
                            if radar.isEvaluated {
                                Text(verbatim: "\(radar.score) / 100 分")
                                    .font(.system(size: 12, weight: .heavy, design: .monospaced))
                                    .monospacedDigit()
                                    .foregroundStyle(radar.level.color)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 1.5)
                                    .background(radar.level.color.opacity(0.13), in: Capsule())
                            }
                            DSStatusBadge(level: radar.level, customText: radar.gradeLabel)
                        }
                        Text("整合出口地区、原生 UDP (STUN) 与 IPv6 旁路、代理规则完备度、本机时区与浏览器语言信号（零重复计分）")
                            .font(DS.Typography.secondary)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    Spacer()

                    Button("WebRTC / DNS 深度体检…") {
                        appState.selectedDashboardSection = .ipAudit
                    }
                    .buttonStyle(.aurora)
                    .controlSize(.small)
                    .fixedSize()
                    .dsPointingHand()

                    Button {
                        guardSvc.refreshPassiveLocalAuditAsync(
                            diagnostics: appState.diagnostics,
                            ipAudit: appState.ipAudit
                        )
                    } label: {
                        HStack(spacing: 4) {
                            if guardSvc.isAuditingLocalEnv { ProgressView().controlSize(.mini) }
                            Text("刷新核查")
                        }
                    }
                    .buttonStyle(.aurora)
                    .controlSize(.small)
                    .fixedSize()
                    .dsPointingHand()
                }

                // 6 维综合评估网格
                if !radar.dimensions.isEmpty {
                    LazyVGrid(
                        columns: [
                            GridItem(.flexible(), spacing: 8),
                            GridItem(.flexible(), spacing: 8),
                            GridItem(.flexible(), spacing: 8),
                        ],
                        spacing: 8
                    ) {
                        ForEach(radar.dimensions) { dim in
                            dimensionCard(dim)
                        }
                    }
                }

                // CLI 安装渠道、多路径冲突与配置作用域核查
                VStack(alignment: .leading, spacing: 7) {
                    HStack(spacing: 8) {
                        Text("Claude Code CLI 环境核查")
                            .font(.system(size: 12, weight: .bold))
                        DSStatusBadge(
                            level: cli.hasMultiInstallConflict ? .notice : (cli.isInstalled ? .normal : .notice),
                            customText: cli.isInstalled ? cli.installChannel : "未检测到 claude"
                        )
                        if cli.isInstalled {
                            Text(verbatim: "版本线索: \(cli.passiveVersionHint) · \(cli.maskedAccountHint)")
                                .font(DS.Typography.monoCaption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer()
                        if cli.hasMultiInstallConflict {
                            Text(verbatim: "发现多处安装: \(cli.installLocationsFound.joined(separator: " / "))")
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(DS.Colors.statusNotice)
                                .lineLimit(1)
                        }
                    }

                    if !cli.binaryPath.isEmpty {
                        Text(verbatim: "可执行路径: \(cli.binaryPath)" + (cli.resolvedPath != cli.binaryPath ? " → \(cli.resolvedPath)" : ""))
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }

                    if cli.envOverrides.isEmpty {
                        Text(verbatim: "✓ ~/.claude/settings.json 未发现异常端点覆盖（\(guardSvc.claudeCLIStatus.statusMessage)）。")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    } else {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(cli.envOverrides) { env in
                                HStack(spacing: 8) {
                                    Text(verbatim: env.source)
                                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(env.isRiskyOverride ? DS.Colors.statusNotice : DS.Colors.download)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 1.5)
                                        .background((env.isRiskyOverride ? DS.Colors.statusNotice : DS.Colors.download).opacity(0.12), in: Capsule())

                                    Text(verbatim: "\(env.key) = \(maskIP(env.maskedValue))")
                                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                                        .lineLimit(1)

                                    Spacer(minLength: 4)

                                    Text(verbatim: env.note)
                                        .font(.system(size: 10))
                                        .foregroundStyle(env.isRiskyOverride ? DS.Colors.statusNotice : .secondary)
                                        .lineLimit(1)
                                }
                            }
                        }
                    }

                    Text(verbatim: cli.scopePrecedenceNote)
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                }
                .padding(11)
                .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control + 1, style: .continuous))

                // 本地 Clash / Mihomo 运行态六项规则细项
                VStack(alignment: .leading, spacing: 7) {
                    HStack {
                        Text("本地 Clash / Mihomo 规则完备度核查")
                            .font(.system(size: 12, weight: .bold))
                        Spacer()
                        DSStatusBadge(level: clash.level, customText: clash.evidenceSource.rawValue)
                    }

                    if clash.isClashDetected && !clash.pillars.isEmpty {
                        LazyVGrid(columns: [GridItem(.flexible(), spacing: 7), GridItem(.flexible(), spacing: 7)], spacing: 7) {
                            ForEach(clash.pillars) { p in
                                HStack(alignment: .top, spacing: 7) {
                                    Circle()
                                        .fill(p.level.color)
                                        .frame(width: 6.5, height: 6.5)
                                        .padding(.top, 4)
                                    VStack(alignment: .leading, spacing: 2) {
                                        HStack {
                                            Text(verbatim: p.title)
                                                .font(.system(size: 11, weight: .semibold))
                                            Spacer()
                                            Text(verbatim: p.statusLabel)
                                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                                .foregroundStyle(p.level.color)
                                        }
                                        Text(verbatim: p.detail)
                                            .font(.system(size: 10))
                                            .foregroundStyle(.secondary)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                }
                                .padding(8.5)
                                .frame(maxWidth: .infinity, alignment: .topLeading)
                                .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
                            }
                        }
                    } else {
                        Text("未检测到本地 Clash / Mihomo 运行实例；若使用 Surge、Sing-box 等其他客户端，可在下方工具区复制参考分流规则。")
                            .font(DS.Typography.secondary)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(11)
                .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control + 1, style: .continuous))
            }
        }
    }

    private func dimensionCard(_ dim: AIFingerprintDimension) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                Text(verbatim: dim.title)
                    .font(.system(size: 11.5, weight: .bold))
                    .lineLimit(1)
                Spacer(minLength: 2)
                Text(verbatim: "\(dim.earnedPoints)/\(dim.weightPoints)")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(dim.level.color)
                DSStatusBadge(level: dim.level, customText: dim.statusBadge)
            }
            Text(verbatim: maskIP(dim.currentFact))
                .font(.system(size: 10.5))
                .foregroundStyle(.primary.opacity(0.85))
                .lineLimit(2)
            Text(verbatim: dim.advice)
                .font(.system(size: 9.5))
                .foregroundStyle(.secondary)
                .lineLimit(2)
        }
        .padding(9.5)
        .frame(maxWidth: .infinity, minHeight: 82, alignment: .topLeading)
        .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control + 1, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: DS.Radius.control + 1, style: .continuous)
                .strokeBorder(dim.level == .anomaly ? DS.Colors.statusAnomaly.opacity(0.42) : DS.Colors.cardBorder(colorScheme), lineWidth: 0.8)
        )
    }
}

// MARK: - Section 4: 官方接口首包测试 · CLI 代理配置 · 多客户端规则导出 · 本机推理监听检查

private struct AIToolsAndExportSectionView: View {
    let appState: AppState
    @ObservedObject var guardSvc: AIGuardService
    @Environment(\.colorScheme) private var colorScheme

    private enum ExportTabKind: String, CaseIterable, Identifiable {
        case proxyRules = "代理客户端分流规则"
        case shellGate = "终端启动前出口检查函数"
        case claudeSettingsJSON = "Claude CLI 代理变量片段"
        var id: String { rawValue }
    }

    @State private var selectedExportTab: ExportTabKind = .proxyRules
    @State private var copiedTag: String? = nil
    @State private var customCLIProxyInput: String = ""

    private func maskIP(_ raw: String) -> String {
        appState.settings.maskPublicIPs ? Fmt.maskIP(raw, masked: true) : raw
    }

    private func copySnippet(_ text: String, tag: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copiedTag = tag
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_400_000_000)
            if copiedTag == tag { copiedTag = nil }
        }
    }

    private var activeExportSnippet: String {
        switch selectedExportTab {
        case .proxyRules:
            let grp = guardSvc.clashSixPillars.detectedAIGroupName
            return AIGuardService.generateAntiBanRules(format: guardSvc.selectedRuleFormat, groupName: grp)
        case .shellGate:
            return AICLIEnvironmentAuditor.generatePreLaunchShellGuardScript()
        case .claudeSettingsJSON:
            let rec = guardSvc.claudeCLIStatus.recommendedProxyURL
            return """
            // 可按需合并至 ~/.claude/settings.json（若已开启 TUN 虚拟网卡则无需添加）：
            {
              "env": {
                "HTTPS_PROXY": "\(rec)",
                "HTTP_PROXY": "\(rec)"
              }
            }
            """
        }
    }

    var body: some View {
        DSCard(padding: DS.Space.md) {
            VStack(alignment: .leading, spacing: DS.Space.md) {
                // 4B. Claude CLI 代理快捷绑定（自动备份原文件，可随时一键还原）
                VStack(alignment: .leading, spacing: 7) {
                    HStack {
                        Text("Claude Code CLI 代理端口快捷配置（可选 · 自动备份 ~/.claude/settings.json）")
                            .font(.system(size: 12, weight: .bold))
                        Spacer()
                        if guardSvc.claudeCLIStatus.backupExists {
                            Button("还原修改前备份") {
                                guardSvc.restoreClaudeCLIBackup()
                            }
                            .buttonStyle(.aurora)
                            .controlSize(.mini)
                            .fixedSize()
                        }
                    }

                    HStack(spacing: 8) {
                        TextField(guardSvc.claudeCLIStatus.recommendedProxyURL, text: $customCLIProxyInput)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 11.5, design: .monospaced))
                            .frame(maxWidth: 280)

                        Button("备份并写入 ~/.claude/settings.json") {
                            let target = customCLIProxyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                ? guardSvc.claudeCLIStatus.recommendedProxyURL
                                : customCLIProxyInput
                            guardSvc.applyClaudeCLIProxyBinding(proxyURL: target)
                        }
                        .buttonStyle(.aurora)
                        .controlSize(.small)
                        .fixedSize()

                        Text(verbatim: guardSvc.claudeCLIStatus.statusMessage)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .padding(11)
                .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control + 1, style: .continuous))
                .onAppear {
                    if customCLIProxyInput.isEmpty {
                        customCLIProxyInput = guardSvc.claudeCLIStatus.recommendedProxyURL
                    }
                }

                // 4C. 多客户端防漏分流规则与启动前出口门禁脚本导出
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("防漏分流规则与终端门禁片段导出")
                            .font(.system(size: 12, weight: .bold))
                        Spacer()

                        DSAuroraDropdownMenu(
                            items: ExportTabKind.allCases.map { tab in
                                DSAuroraMenuItem(id: tab.rawValue, title: tab.rawValue, isSelected: selectedExportTab == tab) {
                                    selectedExportTab = tab
                                }
                            },
                            width: 210,
                            alignTrailing: true
                        ) { isOpen in
                            DSAuroraDropdownTrigger(title: selectedExportTab.rawValue, isOpen: isOpen, minWidth: 185)
                        }

                        if selectedExportTab == .proxyRules {
                            DSAuroraDropdownMenu(
                                items: ProxyRuleClientFormat.allCases.map { fmt in
                                    DSAuroraMenuItem(id: fmt.rawValue, title: fmt.rawValue, isSelected: guardSvc.selectedRuleFormat == fmt) {
                                        guardSvc.selectedRuleFormat = fmt
                                    }
                                },
                                width: 170,
                                alignTrailing: true
                            ) { isOpen in
                                DSAuroraDropdownTrigger(title: guardSvc.selectedRuleFormat.rawValue, isOpen: isOpen, minWidth: 140)
                            }
                        }

                        Button {
                            copySnippet(activeExportSnippet, tag: "export_main")
                        } label: {
                            DSAuroraActionButtonLabel(
                                title: copiedTag == "export_main" ? "已复制片段" : "复制片段",
                                icon: copiedTag == "export_main" ? "checkmark" : "doc.on.doc",
                                prominent: true
                            )
                        }
                        .buttonStyle(.plain)
                        .fixedSize()
                        .dsPointingHand()
                    }

                    Text(verbatim: activeExportSnippet)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.primary.opacity(0.86))
                        .textSelection(.enabled)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .padding(11)
                .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control + 1, style: .continuous))

                // 4D. 本地推理服务监听绑定地址检查
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("本机推理服务监听地址检查")
                            .font(.system(size: 12, weight: .bold))
                        DSInfoHint(
                            text: "检查 Ollama / LM Studio / vLLM 等本地模型进程是否绑定在 0.0.0.0（所有网卡），防止在公共 Wi-Fi 下被同网段设备扫描访问。",
                            id: "aiguard_hint_local_llm"
                        )
                        Spacer()
                        Button("重新扫描") {
                            guardSvc.scanLocalLLMExposuresAsync()
                        }
                        .buttonStyle(.aurora)
                        .controlSize(.mini)
                        .fixedSize()
                    }

                    if guardSvc.localLLMExposures.isEmpty {
                        Text("未发现 Ollama / LM Studio / llama-server / vLLM 相关监听进程。")
                            .font(DS.Typography.secondary)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(guardSvc.localLLMExposures) { exp in
                            HStack(spacing: 8) {
                                DSStatusBadge(
                                    level: exp.isExposedToLAN ? .notice : .normal,
                                    customText: exp.isExposedToLAN ? "绑定全网卡" : "仅本机回环"
                                )
                                Text(verbatim: "\(exp.serviceName) · 进程 \(exp.processName) (:\(exp.port)) · \(maskIP(exp.bindSummary))")
                                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                                    .monospacedDigit()
                                Spacer()
                                if exp.isExposedToLAN {
                                    let tag = "llm_\(exp.id)"
                                    Button(copiedTag == tag ? "已复制参数 ✓" : "复制收敛命令") {
                                        copySnippet(exp.hardenCommand, tag: tag)
                                    }
                                    .buttonStyle(.aurora)
                                    .controlSize(.mini)
                                    .fixedSize()
                                }
                            }
                        }
                    }
                }
                .padding(11)
                .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control + 1, style: .continuous))
            }
        }
    }
}

// MARK: - 配置建议预览与安全应用弹窗（写文件类默认不勾选 · 先讲清影响与撤销方式）

private struct AIRepairChecklistSheet: View {
    let appState: AppState
    @ObservedObject var guardSvc: AIGuardService
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    @State private var selectedIDs: Set<String> = []
    @State private var expandedSnippetIDs: Set<String> = []
    @State private var copiedItemID: String? = nil
    @State private var didApplyInSession: Bool = false
    @State private var appliedTitles: [String] = []
    @State private var logCountBeforeApply: Int = 0

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.md) {
            HStack {
                Image(systemName: "checkmark.shield.fill")
                    .font(.system(size: 18, weight: .bold))
                    .foregroundStyle(DS.Colors.download)
                VStack(alignment: .leading, spacing: 2) {
                    Text("AI 出口保护 · 配置建议与预览")
                        .font(.system(size: 15, weight: .bold))
                    Text("默认不自动勾选任何改文件项；您可以仅复制片段手动粘贴，或确认影响说明后勾选由系统先备份再应用")
                        .font(DS.Typography.secondary)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("关闭") { dismiss() }
                    .buttonStyle(.aurora)
                    .controlSize(.small)
            }

            Divider()

            if didApplyInSession {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        if guardSvc.isExecutingRepair {
                            ProgressView().controlSize(.small)
                            Text("正在应用所选配置并复测环境…")
                                .font(.system(size: 13, weight: .semibold))
                        } else {
                            let remaining = guardSvc.repairPlanItems.count
                            Image(systemName: remaining == 0 ? "checkmark.circle.fill" : "info.circle.fill")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(remaining == 0 ? DS.Colors.statusNormal : DS.Colors.download)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: remaining == 0 ? "已全部应用并复测通过" : "已执行 \(appliedTitles.count) 项，当前剩余 \(remaining) 项建议")
                                    .font(.system(size: 13, weight: .bold))
                                Text("下方列出本次执行记录；如涉及文件修改均已自动备份，可随时一键还原。")
                                    .font(DS.Typography.secondary)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                    }
                    .padding(11)
                    .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control + 1, style: .continuous))

                    let newLogs = Array(guardSvc.shieldLogs.prefix(max(3, guardSvc.shieldLogs.count - logCountBeforeApply)))
                    if !newLogs.isEmpty {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 6) {
                                ForEach(newLogs) { log in
                                    HStack(alignment: .top, spacing: 8) {
                                        DSStatusBadge(level: log.level)
                                        VStack(alignment: .leading, spacing: 1.5) {
                                            Text(verbatim: log.title)
                                                .font(.system(size: 11.5, weight: .semibold))
                                            Text(verbatim: log.detail)
                                                .font(.system(size: 10.5))
                                                .foregroundStyle(.secondary)
                                        }
                                        Spacer()
                                    }
                                    .padding(8)
                                    .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                                }
                            }
                        }
                        .frame(minHeight: 160, maxHeight: 320)
                    }
                }
            } else if guardSvc.repairPlanItems.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 28))
                        .foregroundStyle(DS.Colors.statusNormal)
                    Text("当前未发现需要调整的本地代理或 CLI 配置项")
                        .font(.system(size: 13, weight: .semibold))
                    Text("您的 AI 分流与终端环境已就绪；如需用于其他设备的规则模板，可在页面下方工具区复制。")
                        .font(DS.Typography.secondary)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, minHeight: 180)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(guardSvc.repairPlanItems) { item in
                            repairItemCard(item)
                        }
                    }
                }
                .frame(minHeight: 240, maxHeight: 420)
            }

            Divider()

            HStack {
                Text("提示：所有文件类修改均会先创建 .netmeter.bak 备份，随时可一键还原。")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Spacer()

                if didApplyInSession {
                    if guardSvc.claudeCLIStatus.backupExists {
                        Button("还原 ~/.claude 备份") {
                            guardSvc.restoreClaudeCLIBackup()
                        }
                        .buttonStyle(.aurora)
                    }
                    if !guardSvc.repairPlanItems.isEmpty {
                        Button("返回查看剩余项") {
                            didApplyInSession = false
                            selectedIDs = Set(guardSvc.repairPlanItems.filter { $0.kind == .lockCurrentStickyExitIP }.map(\.id))
                        }
                        .buttonStyle(.aurora)
                    }
                    Button("完成") {
                        dismiss()
                    }
                    .buttonStyle(.auroraProminent)
                    .disabled(guardSvc.isExecutingRepair)
                } else {
                    Button("取消") {
                        dismiss()
                    }
                    .buttonStyle(.aurora)

                    let touchesFiles = guardSvc.repairPlanItems.contains {
                        selectedIDs.contains($0.id) && $0.kind != .lockCurrentStickyExitIP
                    }
                    if selectedIDs.isEmpty {
                        Button("请先勾选要应用的项目") {}
                            .buttonStyle(.aurora)
                            .disabled(true)
                    } else {
                        Button {
                            appliedTitles = guardSvc.repairPlanItems
                                .filter { selectedIDs.contains($0.id) }
                                .map(\.title)
                            logCountBeforeApply = guardSvc.shieldLogs.count
                            didApplyInSession = true
                            guardSvc.executeSelectedRepairs(
                                selectedIDs: selectedIDs,
                                diagnostics: appState.diagnostics,
                                ipAudit: appState.ipAudit
                            )
                        } label: {
                            HStack(spacing: 5) {
                                if guardSvc.isExecutingRepair { ProgressView().controlSize(.small) }
                                Text(touchesFiles
                                     ? "备份原文件并写入配置 (\(selectedIDs.count))"
                                     : "保存本地提醒设置 (\(selectedIDs.count))")
                            }
                        }
                        .buttonStyle(.auroraProminent)
                        .disabled(guardSvc.isExecutingRepair)
                    }
                }
            }
        }
        .padding(18)
        .frame(width: 680)
        .onAppear {
            // 仅纯本地零文件改动项默认预选；涉及外部配置文件项一律默认不勾选，由用户知情后勾选！
            selectedIDs = Set(
                guardSvc.repairPlanItems
                    .filter { $0.kind == .lockCurrentStickyExitIP }
                    .map(\.id)
            )
        }
    }

    private func repairItemCard(_ item: AIRepairPlanItem) -> some View {
        let isChecked = selectedIDs.contains(item.id)
        let isExpanded = expandedSnippetIDs.contains(item.id)

        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                Toggle("", isOn: Binding(
                    get: { isChecked },
                    set: { val in
                        if val { selectedIDs.insert(item.id) } else { selectedIDs.remove(item.id) }
                    }
                ))
                .toggleStyle(.checkbox)
                .labelsHidden()
                .padding(.top, 2)

                VStack(alignment: .leading, spacing: 4) {
                    let writesExternalFile = (item.kind != .lockCurrentStickyExitIP)
                    HStack(spacing: 6) {
                        Text(verbatim: item.title)
                            .font(.system(size: 13, weight: .bold))
                        Text(writesExternalFile ? "会改配置文件 · 自动备份" : "仅本地偏好 · 不改文件")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(writesExternalFile ? DS.Colors.statusNotice : DS.Colors.statusNormal)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background((writesExternalFile ? DS.Colors.statusNotice : DS.Colors.statusNormal).opacity(0.14), in: Capsule())
                        Spacer()
                        if let snippet = item.manualSnippet {
                            Button(copiedItemID == item.id ? "已复制片段 ✓" : "仅复制配置片段（不自动改文件）") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(snippet, forType: .string)
                                copiedItemID = item.id
                            }
                            .buttonStyle(.aurora)
                            .controlSize(.small)

                            Button(isExpanded ? "收起预览" : "预览内容") {
                                if isExpanded { expandedSnippetIDs.remove(item.id) } else { expandedSnippetIDs.insert(item.id) }
                            }
                            .buttonStyle(.plain)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(DS.Colors.download)
                            .dsPointingHand()
                        }
                    }

                    Text(verbatim: item.summary)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.primary.opacity(0.9))

                    VStack(alignment: .leading, spacing: 2.5) {
                        Text(verbatim: "• 目标位置：\(item.targetPath)")
                        Text(verbatim: "• 影响范围：\(item.impactNote)")
                        Text(verbatim: "• 撤销方式：\(item.undoNote)")
                    }
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)

                    if isExpanded, let snippet = item.manualSnippet {
                        Text(verbatim: snippet)
                            .font(.system(size: 10, design: .monospaced))
                            .textSelection(.enabled)
                            .padding(8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                }
            }
        }
        .padding(12)
        .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.card, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: DS.Radius.card, style: .continuous)
                .strokeBorder(isChecked ? DS.Colors.download.opacity(0.45) : DS.Colors.cardBorder(colorScheme), lineWidth: 1)
        )
    }
}
