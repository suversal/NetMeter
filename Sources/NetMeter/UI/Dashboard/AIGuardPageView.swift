import AppKit
import SwiftUI

/// AI 护航中心（对标并超越 ai-net-guard：三跳链路透视 · SIGSTOP 温和冻结保上下文 · 6 维防封指纹雷达 · AI 网关 TTFB · 防封规则与本地大模型加固）
struct AIGuardPageView: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var guardSvc: AIGuardService
    @Environment(\.colorScheme) private var colorScheme

    @State private var claudeProxyDraft: String = ""
    @State private var copiedRuleToast: Bool = false
    @State private var copiedHardenCmdId: String? = nil

    init(appState: AppState) {
        self.appState = appState
        self._guardSvc = ObservedObject(wrappedValue: appState.aiGuard)
    }

    private func maskIP(_ raw: String) -> String {
        appState.settings.maskPublicIPs ? Fmt.maskIP(raw, masked: true) : raw
    }

    private var todayAIAppsTraffic: [AppUsageRow] {
        let keywords = ["claude", "chatgpt", "cursor", "windsurf", "codex", "antigravity", "agy", "aider", "cherry", "chatbox", "ollama", "lm studio", "deepseek", "gemini"]
        return appState.allTodayRealApps.filter { row in
            let hay = "\(row.process) \(row.displayName) \(row.bundleId)".lowercased()
            return keywords.contains { hay.contains($0) }
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DS.Space.md) {
                if let danger = guardSvc.activeDangerBanner {
                    dangerAlertBanner(danger)
                }

                shieldControlHeroCard
                threeHopProcessRouteCard
                fingerprintRadarCard
                gatewayStreamingHealthCard
                hardeningToolkitCard

                if !guardSvc.shieldLogs.isEmpty {
                    eventTimelineCard
                }
            }
            .padding(DS.Space.md)
        }
        .onAppear {
            appState.refreshAIGuardNow(forceProcessRefresh: true)
            guardSvc.scanLocalLLMExposuresAsync()
            if claudeProxyDraft.isEmpty {
                claudeProxyDraft = guardSvc.claudeCLIStatus.configuredHTTPSProxy.isEmpty
                    ? guardSvc.claudeCLIStatus.recommendedProxyURL
                    : guardSvc.claudeCLIStatus.configuredHTTPSProxy
            }
        }
    }

    // MARK: - Danger Alert Banner

    private func dangerAlertBanner(_ message: String) -> some View {
        HStack(spacing: DS.Space.sm) {
            Image(systemName: "exclamationmark.shield.fill")
                .font(.system(size: 16, weight: .bold))
                .foregroundStyle(DS.Colors.statusAnomaly)

            VStack(alignment: .leading, spacing: 2) {
                Text(guardSvc.isShieldEnabled ? "防漏护航盾已介入拦截" : "检测到 AI 网络暴露风险（当前未开启自动拦截）")
                    .font(.system(size: 12.5, weight: .bold))
                    .foregroundStyle(DS.Colors.statusAnomaly)
                Text(verbatim: message)
                    .font(DS.Typography.secondary)
                    .foregroundStyle(.primary.opacity(0.9))
            }

            Spacer()

            if !guardSvc.frozenPIDs.isEmpty {
                Button("立即解冻恢复") {
                    guardSvc.resumeAllFrozenProcesses(reason: "用户在告警横幅手动点击恢复")
                }
                .buttonStyle(.borderedProminent)
                .tint(DS.Colors.download)
                .controlSize(.small)
                .fixedSize()
            } else if !guardSvc.isShieldEnabled {
                Button("开启自动冻结保护") {
                    guardSvc.isShieldEnabled = true
                }
                .buttonStyle(.borderedProminent)
                .tint(DS.Colors.statusAnomaly)
                .controlSize(.small)
                .fixedSize()
            }
        }
        .padding(DS.Space.md)
        .background(DS.Colors.statusAnomaly.opacity(0.12), in: RoundedRectangle(cornerRadius: DS.Radius.card, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: DS.Radius.card, style: .continuous)
                .strokeBorder(DS.Colors.statusAnomaly.opacity(0.42), lineWidth: 1)
        )
    }

    // MARK: - 1. 防漏护航盾核心控制台

    private var shieldControlHeroCard: some View {
        let currentProxyIP = !guardSvc.verifiedAIExitIP.isEmpty ? guardSvc.verifiedAIExitIP : appState.diagnostics.proxyPublicIP
        let validProxy = currentProxyIP.contains(".") && currentProxyIP != "未开启代理" && currentProxyIP != appState.diagnostics.directPublicIP
        let verifiedBadgeText: String? = {
            if !guardSvc.verifiedAIExitIP.isEmpty {
                let flag = NetworkDiagnosticsService.isoCountryFlag(guardSvc.verifiedAICountryCode)
                let colo = guardSvc.verifiedAIColo.isEmpty ? "" : "(\(guardSvc.verifiedAIColo))"
                return "Claude/GPT 实测出口: \(flag) \(guardSvc.verifiedAICountryCode)\(colo) · \(maskIP(guardSvc.verifiedAIExitIP))"
            }
            if guardSvc.isVerifyingAIRoute {
                return "正在核验 Claude 隧道出口…"
            }
            return nil
        }()

        return DSCard(padding: DS.Space.md) {
            VStack(alignment: .leading, spacing: DS.Space.md) {
                HStack(alignment: .center, spacing: DS.Space.md) {
                    ZStack {
                        Circle()
                            .fill((guardSvc.isShieldEnabled ? DS.Colors.statusNormal : DS.Colors.download).opacity(0.15))
                            .frame(width: 44, height: 44)
                        Image(systemName: guardSvc.isShieldEnabled ? "checkmark.shield.fill" : "brain.head.profile")
                            .font(.system(size: 20, weight: .bold))
                            .foregroundStyle(guardSvc.isShieldEnabled ? DS.Colors.statusNormal : DS.Colors.download)
                    }

                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 7) {
                            Text("AI 防漏护航盾 (Kill Switch)")
                                .font(.system(size: 15, weight: .bold))
                            DSInfoHint(
                                text: "开启后一旦检测到代理闪断、误切香港/大陆禁区或同国跳 IP，将毫秒级向 Claude/ChatGPT/Cursor 发送 SIGSTOP 冻结信号暂停发包（完整保留终端与对话上下文），待代理恢复自动发送 SIGCONT 无感续传。",
                                id: "aiguard_hint_killswitch"
                            )
                            if let _ = guardSvc.pauseUntilDate {
                                DSStatusBadge(level: .notice, customText: String(format: "暂停中 %02d:%02d", guardSvc.pauseRemainingSeconds / 60, guardSvc.pauseRemainingSeconds % 60))
                            } else if guardSvc.isShieldEnabled {
                                DSStatusBadge(level: guardSvc.activeDangerBanner == nil ? .normal : .anomaly, customText: guardSvc.activeDangerBanner == nil ? "实时护航中" : "已冻结拦截")
                            } else {
                                DSStatusBadge(level: .notice, customText: "仅被动透视")
                            }
                            if let verifiedBadgeText {
                                Text(verbatim: verifiedBadgeText)
                                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(validProxy ? DS.Colors.statusNormal : .secondary)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 2.5)
                                    .background((validProxy ? DS.Colors.statusNormal : Color.secondary).opacity(0.12), in: Capsule())
                                    .lineLimit(1)
                            }
                        }
                        Text("防止代理闪断、订阅刷新、Mac 合盖唤醒或分流漏配瞬间把真实国内 IP 发给 Anthropic / OpenAI 导致连坐封号")
                            .font(DS.Typography.secondary)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    Spacer()

                    Toggle("启用自动护航", isOn: $guardSvc.isShieldEnabled)
                        .toggleStyle(.switch)
                        .font(.system(size: 12.5, weight: .semibold))
                        .fixedSize()
                }

                Divider().opacity(0.55)

                // 策略选择 + 唤醒保护 + Sticky IP 围栏 + 切节点暂停窗口
                HStack(spacing: DS.Space.md) {
                    HStack(spacing: 6) {
                        Text("触发动作")
                            .font(DS.Typography.secondaryMedium)
                            .foregroundStyle(.secondary)
                        Picker("", selection: $guardSvc.actionMode) {
                            ForEach(AIShieldActionMode.allCases) { m in
                                Text(m.rawValue).tag(m)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 234)
                    }

                    Toggle("合盖唤醒头 5s 防抢跑", isOn: $guardSvc.wakeProtectionEnabled)
                        .toggleStyle(.checkbox)
                        .font(DS.Typography.secondaryMedium)
                        .fixedSize()

                    DSInfoHint(
                        text: "Mac 开盖唤醒瞬间 Wi‑Fi 往往先于 Clash/Surge 恢复，未保护的 AI 客户端会在头 2 秒直连重连暴露国内 IP。开启后唤醒头 5 秒自动暂挂 AI 发包。",
                        id: "aiguard_hint_wake"
                    )

                    Spacer(minLength: 4)

                    // Sticky IP 固定出口锁定
                    if guardSvc.isStickyIPLocked {
                        HStack(spacing: 5) {
                            Image(systemName: "lock.fill")
                                .font(.system(size: 10))
                                .foregroundStyle(DS.Colors.upload)
                            Text(verbatim: "围栏: \(maskIP(guardSvc.lockedStickyIP))")
                                .font(DS.Typography.monoCaption)
                            Button("解锁") {
                                guardSvc.unlockStickyIP()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3.5)
                        .background(DS.Colors.upload.opacity(0.12), in: Capsule())
                        .fixedSize()
                    } else {
                        Button {
                            guardSvc.lockCurrentExitIP(currentProxyIP)
                        } label: {
                            Label("锁定当前出口 IP", systemImage: "lock.shield")
                                .font(.system(size: 11, weight: .medium))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(!validProxy)
                        .fixedSize()
                        .dsTooltip("锁定当前代理 IP 为唯一合法出口；若自动测速在同国切换到其他节点也将立即冻结告警", id: "aiguard_lock_sticky", preferredEdge: .bottom)
                    }

                    // 临时暂停倒计时菜单（方便用户主动切节点）
                    if guardSvc.pauseUntilDate != nil {
                        Button("结束暂停") {
                            guardSvc.resumeFromPause()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .fixedSize()
                    } else {
                        Menu {
                            Button("暂停 5 分钟（切节点推荐）") { guardSvc.pauseShield(minutes: 5) }
                            Button("暂停 15 分钟") { guardSvc.pauseShield(minutes: 15) }
                            Button("暂停 30 分钟") { guardSvc.pauseShield(minutes: 30) }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "pause.circle")
                                    .font(.system(size: 11))
                                Text("切节点暂停")
                                    .font(.system(size: 11, weight: .medium))
                            }
                        }
                        .menuStyle(.borderedButton)
                        .controlSize(.small)
                        .fixedSize()
                    }
                }
            }
        }
    }

    // MARK: - 2. AI 应用三跳动态链路透视 + 今日 AI 上下文流量账本

    private var threeHopProcessRouteCard: some View {
        let aiApps = todayAIAppsTraffic
        let todayAIUp = aiApps.reduce(UInt64(0)) { $0 &+ $1.wanUp }
        let todayAIDown = aiApps.reduce(UInt64(0)) { $0 &+ $1.wanDown }

        return DSCard(padding: DS.Space.md) {
            VStack(alignment: .leading, spacing: DS.Space.md) {
                HStack {
                    Image(systemName: "point.3.filled.connected.trianglepath.dotted")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(DS.Colors.download)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 5) {
                            Text("AI 进程三跳动态链路透视与遥测分裂监测")
                                .font(DS.Typography.sectionTitle)
                            DSInfoHint(
                                text: "实时还原「AI 进程 → 本地代理端口/TUN 隧道 → 远端落地出口」完整三跳。若主对话走代理但内置风控遥测 (statsig/sentry) 走物理网卡直连，将标红提示「遥测分裂泄漏」。",
                                id: "aiguard_hint_3hop"
                            )
                        }
                        Text(verbatim: "今日 AI 上下文累计：上传 \(Fmt.bytes(todayAIUp)) · 流式接收 \(Fmt.bytes(todayAIDown))")
                            .font(DS.Typography.secondary)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()

                    if !guardSvc.frozenPIDs.isEmpty {
                        Button("一键解冻全部 (\(guardSvc.frozenPIDs.count))") {
                            guardSvc.resumeAllFrozenProcesses(reason: "用户点击一键解冻")
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .fixedSize()
                    }

                    Button {
                        appState.refreshAIGuardNow(forceProcessRefresh: true)
                    } label: {
                        Label("刷新链路", systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .fixedSize()
                }

                if guardSvc.watchedProcesses.isEmpty {
                    HStack(spacing: 8) {
                        Image(systemName: "Checkmark.circle".lowercased())
                            .foregroundStyle(DS.Colors.statusNormal)
                        Text("当前未检测到运行中的海外 AI 桌面端或 CLI 代理进程（支持自动发现 Claude、Claude Code、ChatGPT、Codex、Cursor、Windsurf、Antigravity、Ollama 等）。")
                            .font(DS.Typography.secondary)
                            .foregroundStyle(.secondary)
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control + 1, style: .continuous))
                } else {
                    VStack(spacing: 8) {
                        ForEach(guardSvc.watchedProcesses) { item in
                            watchedProcessRow(item)
                        }
                    }
                }

                // 今日 AI 上下文流量排行条（含 Agent 暴走高频上传提示）
                if !aiApps.isEmpty {
                    Divider().opacity(0.5)
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("今日 AI 应用上下文消耗明细（Prompt/代码库上传 ↑ · Token 流式生成 ↓）")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(.secondary)
                            Spacer()
                            if todayAIUp >= 500_000_000 {
                                DSStatusBadge(level: .notice, customText: "Agent 大体积上下文上传偏高")
                            }
                        }

                        LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 7) {
                            ForEach(aiApps.prefix(6)) { app in
                                HStack(spacing: 8) {
                                    VStack(alignment: .leading, spacing: 1.5) {
                                        Text(verbatim: app.displayName)
                                            .font(.system(size: 11.5, weight: .semibold))
                                            .lineLimit(1)
                                        Text(verbatim: app.isProxiedEstimate ? "经代理归因" : "直接套接字")
                                            .font(.system(size: 9.5))
                                            .foregroundStyle(.tertiary)
                                    }
                                    Spacer(minLength: 4)
                                    VStack(alignment: .trailing, spacing: 1.5) {
                                        Text(verbatim: "↑ \(Fmt.bytes(app.wanUp))")
                                            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                            .foregroundStyle(DS.Colors.upload)
                                        Text(verbatim: "↓ \(Fmt.bytes(app.wanDown))")
                                            .font(.system(size: 10.5, design: .monospaced))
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

    private func watchedProcessRow(_ item: AIWatchedProcessItem) -> some View {
        let isLeak = !item.isLocalModelOnly && (item.hasSplitTelemetryLeak || !item.relayHop.isSafeForOverseasAI)
        let hopTint: Color = isLeak ? DS.Colors.statusAnomaly : (item.isFrozenSIGSTOP ? DS.Colors.statusNotice : DS.Colors.download)

        return HStack(spacing: 10) {
            // Hop 1: AI 应用与 PID
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(verbatim: item.displayName)
                        .font(.system(size: 12.5, weight: .bold))
                        .lineLimit(1)
                    if item.isFrozenSIGSTOP {
                        Text("已冻结保上下文")
                            .font(.system(size: 9.5, weight: .bold))
                            .foregroundStyle(DS.Colors.statusNotice)
                            .padding(.horizontal, 5.5)
                            .padding(.vertical, 1.5)
                            .background(DS.Colors.statusNotice.opacity(0.16), in: Capsule())
                    } else if item.hasSplitTelemetryLeak {
                        Text("遥测分裂泄漏")
                            .font(.system(size: 9.5, weight: .bold))
                            .foregroundStyle(DS.Colors.statusAnomaly)
                            .padding(.horizontal, 5.5)
                            .padding(.vertical, 1.5)
                            .background(DS.Colors.statusAnomaly.opacity(0.16), in: Capsule())
                    }
                }
                let pidDesc = item.memberPIDs.count > 1 ? "共 \(item.memberPIDs.count) 个实例" : "PID \(item.pid)"
                Text(verbatim: "\(item.roleTag) · \(pidDesc) · \(item.activeSocketCount) 连接")
                    .font(DS.Typography.monoCaption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(width: 215, alignment: .leading)

            // 三跳可视化链路胶囊：App -> Relay -> Exit
            HStack(spacing: 6) {
                Text(verbatim: item.rawProcess)
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Color.primary.opacity(0.06), in: Capsule())
                    .lineLimit(1)

                Image(systemName: "arrow.right")
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(.tertiary)

                Text(verbatim: item.relayHop.badgeText)
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(hopTint)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(hopTint.opacity(0.13), in: Capsule())
                    .lineLimit(1)

                Image(systemName: "arrow.right")
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(.tertiary)

                Text(verbatim: maskExitString(item.exitBadge))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(isLeak ? DS.Colors.statusAnomaly : .primary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            // 实时速率与单进程冻结控制
            HStack(spacing: 8) {
                if item.upRate > 1 || item.downRate > 1 {
                    VStack(alignment: .trailing, spacing: 1) {
                        Text(verbatim: "↑ \(Fmt.menuRate(item.upRate))")
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .foregroundStyle(DS.Colors.upload)
                        Text(verbatim: "↓ \(Fmt.menuRate(item.downRate))")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(DS.Colors.download)
                    }
                    .frame(width: 78, alignment: .trailing)
                }

                if !item.isHostProtected && !item.isLocalModelOnly && item.pid > 100 {
                    Button(item.isFrozenSIGSTOP ? "恢复" : "冻结") {
                        guardSvc.toggleFreezeSingleProcess(item)
                        appState.refreshAIGuardNow(forceProcessRefresh: true)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .fixedSize()
                }
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 8.5)
        .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control + 1, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: DS.Radius.control + 1, style: .continuous)
                .strokeBorder(isLeak ? DS.Colors.statusAnomaly.opacity(0.45) : DS.Colors.cardBorder(colorScheme), lineWidth: 0.85)
        )
    }

    private func maskExitString(_ text: String) -> String {
        guard appState.settings.maskPublicIPs else { return text }
        let parts = text.split(separator: " ")
        return parts.map { token in
            let s = String(token)
            if s.filter({ $0 == "." }).count == 3 {
                return Fmt.maskIP(s, masked: true)
            }
            return s
        }.joined(separator: " ")
    }

    // MARK: - 3. Claude / ChatGPT 6 维防封环境一致性雷达

    private var fingerprintRadarCard: some View {
        let radar = guardSvc.fingerprintRadar
        return DSCard(padding: DS.Space.md) {
            VStack(alignment: .leading, spacing: DS.Space.md) {
                HStack {
                    Image(systemName: "person.text.rectangle.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(DS.Colors.upload)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 5) {
                            Text("Claude / ChatGPT 环境自洽与防封号风险评估 (6 维雷达)")
                                .font(DS.Typography.sectionTitle)
                            DSInfoHint(
                                text: "综合本机系统时区 (TimeZone)、系统语言 (Locale)、出口地区禁令、IP 原生/住宅血统、WebRTC 旁路及会话 Sticky IP 固定性打分，精准定位触发 Anthropic/OpenAI 风控的短板。",
                                id: "aiguard_hint_radar"
                            )
                        }
                        Text("很多账号并非因为代理不通被封，而是「东八区系统时区 + 频繁跳变机房 IP + 遥测直连侧漏」叠加触发了自动化风控")
                            .font(DS.Typography.secondary)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()

                    HStack(spacing: 8) {
                        Text(verbatim: "\(radar.score) / 100 分")
                            .font(.system(size: 16, weight: .heavy, design: .rounded))
                            .foregroundStyle(radar.level.color)
                        DSStatusBadge(level: radar.level, customText: radar.gradeLabel)
                    }

                    Button {
                        appState.ipAudit.runFullAudit(diagnostics: appState.diagnostics)
                    } label: {
                        HStack(spacing: 4) {
                            if appState.ipAudit.isRunningFullAudit { ProgressView().controlSize(.mini) }
                            Text("联动深查 IP 血统")
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .fixedSize()
                }

                LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
                    ForEach(radar.dimensions) { dim in
                        VStack(alignment: .leading, spacing: 5) {
                            HStack {
                                Text(verbatim: dim.title)
                                    .font(.system(size: 12, weight: .bold))
                                Spacer()
                                Text(verbatim: "\(dim.earnedPoints)/\(dim.weightPoints) 分 · \(dim.statusBadge)")
                                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(dim.level.color)
                                    .padding(.horizontal, 6.5)
                                    .padding(.vertical, 2)
                                    .background(dim.level.color.opacity(0.14), in: Capsule())
                            }

                            Text(verbatim: maskExitString(dim.currentFact))
                                .font(DS.Typography.monoCaption)
                                .foregroundStyle(.primary.opacity(0.88))
                                .lineLimit(1)

                            Text(verbatim: dim.advice)
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                        .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control + 1, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: DS.Radius.control + 1, style: .continuous)
                                .strokeBorder(dim.level == .anomaly ? DS.Colors.statusAnomaly.opacity(0.42) : DS.Colors.cardBorder(colorScheme), lineWidth: 0.8)
                        )
                    }
                }
            }
        }
    }

    // MARK: - 4. AI 网关流式响应健康度 (TTFB)

    private var gatewayStreamingHealthCard: some View {
        DSCard(padding: DS.Space.md) {
            VStack(alignment: .leading, spacing: DS.Space.md) {
                HStack {
                    Image(systemName: "waveform.path.ecg.rectangle.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(DS.Colors.statusNormal)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 5) {
                            Text("五大 AI 官方网关流式首包响应健康度 (TTFB)")
                                .font(DS.Typography.sectionTitle)
                            DSInfoHint(
                                text: "TTFB (Time To First Byte) 衡量 TLS 握手到收到网关首个响应字节的耗时：< 350ms 流式打字丝滑；> 900ms 或超时会导致 Claude Code / Cursor 频繁报连接中断。",
                                id: "aiguard_hint_ttfb"
                            )
                        }
                        Text("一键并发实测 Anthropic、OpenAI、Cursor、Gemini 与 DeepSeek 边缘网关真实握手延迟与区域放行状态")
                            .font(DS.Typography.secondary)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()

                    Button {
                        guardSvc.runGatewayHealthProbe()
                    } label: {
                        HStack(spacing: 4) {
                            if guardSvc.isProbingGateways { ProgressView().controlSize(.mini) }
                            Text(guardSvc.isProbingGateways ? "探测中…" : "测试网关 TTFB")
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(guardSvc.isProbingGateways)
                    .fixedSize()
                }

                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 5), spacing: 8) {
                    ForEach(guardSvc.gatewayItems) { gw in
                        VStack(alignment: .leading, spacing: 5) {
                            Text(verbatim: gw.name)
                                .font(.system(size: 11.5, weight: .bold))
                                .lineLimit(1)
                            Text(verbatim: gw.providerTag)
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)

                            Spacer(minLength: 2)

                            if gw.isChecking {
                                ProgressView().controlSize(.mini)
                            } else {
                                Text(verbatim: gw.statusLabel)
                                    .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                                    .foregroundStyle(gw.statusLabel == "待探测" ? .secondary : gw.level.color)
                                    .lineLimit(1)
                            }
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, minHeight: 74, alignment: .topLeading)
                        .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control + 1, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: DS.Radius.control + 1, style: .continuous)
                                .strokeBorder(gw.level == .anomaly && gw.statusLabel != "待探测" ? DS.Colors.statusAnomaly.opacity(0.4) : DS.Colors.cardBorder(colorScheme), lineWidth: 0.8)
                        )
                    }
                }
            }
        }
    }

    // MARK: - 5. 一键防漏加固百宝箱

    private var hardeningToolkitCard: some View {
        let cli = guardSvc.claudeCLIStatus
        let ruleSnippet = AIGuardService.generateAntiBanRules(format: guardSvc.selectedRuleFormat)

        return DSCard(padding: DS.Space.md) {
            VStack(alignment: .leading, spacing: DS.Space.md) {
                HStack {
                    Image(systemName: "wrench.and.screwdriver.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(DS.Colors.download)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("AI 防封与本地推理安全加固百宝箱")
                            .font(DS.Typography.sectionTitle)
                        Text("涵盖 Claude Code 终端显式代理加固、5 大代理客户端防跳 IP 规则生成、以及 Ollama / LM Studio 局域网裸奔巡检")
                            .font(DS.Typography.secondary)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()
                }

                // 5A. Claude CLI ~/.claude/settings.json 代理绑定
                VStack(alignment: .leading, spacing: 7) {
                    HStack {
                        Image(systemName: cli.isBoundProperly ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle(cli.isBoundProperly ? DS.Colors.statusNormal : DS.Colors.statusNotice)
                        Text("Claude Code CLI (~/.claude/settings.json) 显式代理绑定核查")
                            .font(.system(size: 12, weight: .bold))
                        Spacer()
                        if cli.backupExists {
                            Button("回滚恢复原配置") {
                                guardSvc.restoreClaudeCLIBackup()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                            .fixedSize()
                        }
                    }

                    Text(verbatim: cli.statusMessage)
                        .font(DS.Typography.secondary)
                        .foregroundStyle(.secondary)

                    HStack(spacing: DS.Space.xs) {
                        TextField("例如 http://127.0.0.1:7897", text: $claudeProxyDraft)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12, design: .monospaced))
                            .frame(maxWidth: 260)

                        Button("一键写入代理绑定（自动备份）") {
                            guardSvc.applyClaudeCLIProxyBinding(proxyURL: claudeProxyDraft)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .fixedSize()

                        Spacer()
                    }
                }
                .padding(11)
                .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control + 1, style: .continuous))

                // 5B. 本地大模型端口局域网暴露巡检
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("本机大模型与推理端口 (Ollama / LM Studio / vLLM / ComfyUI) 局域网暴露巡检")
                            .font(.system(size: 12, weight: .bold))
                        DSInfoHint(
                            text: "若本地推理端口绑定在 0.0.0.0，咖啡厅或公司同一 Wi‑Fi 下的任何人都能免密调用你的本机大模型或读取上下文，应改为仅监听 127.0.0.1。",
                            id: "aiguard_hint_local_llm"
                        )
                        Spacer()
                        Button("重新扫描端口") {
                            guardSvc.scanLocalLLMExposuresAsync()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .fixedSize()
                    }

                    if guardSvc.localLLMExposures.isEmpty {
                        Text("✓ 当前未发现暴露在局域网的 Ollama (:11434) / LM Studio (:1234) / ComfyUI (:8188) 本地大模型监听端口。")
                            .font(DS.Typography.secondary)
                            .foregroundStyle(DS.Colors.statusNormal)
                    } else {
                        ForEach(guardSvc.localLLMExposures) { exp in
                            HStack(spacing: 8) {
                                DSStatusBadge(
                                    level: exp.isExposedToLAN ? .anomaly : .normal,
                                    customText: exp.isExposedToLAN ? "局域网裸奔" : "仅本机安全"
                                )
                                Text(verbatim: "\(exp.serviceName) (:\(exp.port)) · \(exp.bindSummary)")
                                    .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                                Spacer()
                                if exp.isExposedToLAN {
                                    Button(copiedHardenCmdId == exp.id ? "已复制加固方案" : "复制收敛方案") {
                                        NSPasteboard.general.clearContents()
                                        NSPasteboard.general.setString(exp.hardenCommand, forType: .string)
                                        copiedHardenCmdId = exp.id
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.mini)
                                    .fixedSize()
                                }
                            }
                        }
                    }
                }
                .padding(11)
                .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control + 1, style: .continuous))

                // 5C. 5 大代理客户端防封规则生成器
                VStack(alignment: .leading, spacing: 7) {
                    HStack {
                        Text("代理客户端「固定单节点 + 禁 QUIC + 禁 STUN + 遥测同出口」防封规则导出")
                            .font(.system(size: 12, weight: .bold))
                        Spacer()
                        Picker("", selection: $guardSvc.selectedRuleFormat) {
                            ForEach(ProxyRuleClientFormat.allCases) { fmt in
                                Text(fmt.rawValue).tag(fmt)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 160)

                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(ruleSnippet, forType: .string)
                            copiedRuleToast = true
                            Task { @MainActor in
                                try? await Task.sleep(nanoseconds: 1_500_000_000)
                                copiedRuleToast = false
                            }
                        } label: {
                            Label(copiedRuleToast ? "已复制规则" : "复制规则片段", systemImage: copiedRuleToast ? "checkmark" : "doc.on.doc")
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .fixedSize()
                    }

                    Text(verbatim: ruleSnippet)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.primary.opacity(0.86))
                        .textSelection(.enabled)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .padding(11)
                .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control + 1, style: .continuous))
            }
        }
    }

    // MARK: - 6. 护航事件日志

    private var eventTimelineCard: some View {
        DSCard(padding: DS.Space.md) {
            VStack(alignment: .leading, spacing: DS.Space.sm) {
                Text("AI 护航动作日志")
                    .font(DS.Typography.sectionTitle)

                ForEach(guardSvc.shieldLogs.prefix(8)) { log in
                    HStack(alignment: .top, spacing: 8) {
                        Text(verbatim: Fmt.timeHMSFormatter.string(from: log.timestamp))
                            .font(DS.Typography.monoCaption)
                            .foregroundStyle(.tertiary)
                            .frame(width: 64, alignment: .leading)
                        DSStatusBadge(level: log.level)
                        VStack(alignment: .leading, spacing: 1.5) {
                            Text(verbatim: log.title)
                                .font(.system(size: 11.5, weight: .semibold))
                            Text(verbatim: log.detail)
                                .font(DS.Typography.secondary)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                    .padding(.vertical, 3)
                }
            }
        }
    }
}
