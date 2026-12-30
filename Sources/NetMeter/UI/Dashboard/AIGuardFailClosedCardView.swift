import SwiftUI

/// AI 防直连保护主控卡片：直接守护用户现有 Clash 策略组（零破坏现有分流规则）+ 自由控制节点/IP/地区粒度 + CLI 代理兜底
struct AIGuardFailClosedCardView: View {
    let appState: AppState
    @ObservedObject var guardSvc: AIGuardService
    @Environment(\.colorScheme) private var colorScheme
    @State private var showCLISettings: Bool = false
    @State private var showDisableConfirm: Bool = false

    private func maskIP(_ raw: String) -> String {
        appState.settings.maskPublicIPs ? Fmt.maskIP(raw, masked: true) : raw
    }

    private var snap: AIGuardCoordinatorSnapshot { guardSvc.guardSnapshot }
    private var policy: AIGuardPolicyConfig { guardSvc.guardPolicy }
    private var runtime: MihomoGuardRuntimeSnapshot { snap.lastRuntime }

    private var selectedGroupName: String {
        if !policy.guardedGroupName.isEmpty { return policy.guardedGroupName }
        return runtime.guardedGroupName
    }

    private var currentActiveNode: String {
        if !runtime.guardedGroupNow.isEmpty && runtime.guardedGroupNow.uppercased() != "REJECT" {
            return runtime.guardedGroupNow
        }
        return snap.rememberedSafeNode
    }

    private var currentObservedIP: String {
        if case .protected(let v) = snap.state, !v.primaryIP.isEmpty {
            return v.primaryIP
        }
        if let p = snap.lastProbe, p.isValid {
            return p.observedIP
        }
        let ai = guardSvc.splitExitComparison.claudeAIHandshake
        if ai.isReady && !ai.ip.isEmpty { return ai.ip }
        return ""
    }

    private var statusColor: Color {
        switch snap.state {
        case .protected: return DS.Colors.statusNormal
        case .blocked, .validating, .arming, .blocking, .allowing: return DS.Colors.statusNotice
        case .enforcementLost, .recoveryRequired: return DS.Colors.statusAnomaly
        case .degraded: return DS.Colors.statusNotice
        case .disabled: return .secondary
        }
    }

    private var statusIcon: String {
        switch snap.state {
        case .protected: return "checkmark.shield.fill"
        case .blocked, .validating, .blocking, .arming: return "lock.shield.fill"
        case .allowing: return "arrow.triangle.2.circlepath.circle.fill"
        case .enforcementLost, .recoveryRequired: return "exclamationmark.shield.fill"
        case .degraded: return "shield.slash.fill"
        case .disabled: return "shield.lefthalf.filled"
        }
    }

    private var isLastMessageError: Bool {
        let m = guardSvc.lastGuardOperationMessage
        return m.contains("失败") || m.contains("错误") || m.contains("未通过") || m.contains("回滚") || m.contains("未检测到")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.sm) {
            headerRow

            if !guardSvc.lastGuardOperationMessage.isEmpty && (isLastMessageError || !policy.isEnforcementEnabled) {
                feedbackBanner
            }

            // 1. 守护对象：直接选择用户现有的 Clash 策略组（完全不破坏原有分流规则）
            targetGroupSelectorRow

            // 2. 放行条件（粒度由用户自由组合：节点 / 出口 IP / 国家地区）
            granularityRulesGrid

            // 3. 运行态实时状态面板
            if policy.isEnforcementEnabled {
                activeStatusPanel
            }

            Divider().opacity(0.45)

            // 4. 可折叠 CLI 本地强保护代理（Phase 2 兜底）
            cliProxyDisclosureRow
            if showCLISettings {
                cliProxySettingsPanel
            }
        }
        .padding(DS.Space.md)
        .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.card, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: DS.Radius.card, style: .continuous)
                .strokeBorder(
                    policy.isEnforcementEnabled ? statusColor.opacity(0.45) : DS.Colors.cardBorder(colorScheme),
                    lineWidth: policy.isEnforcementEnabled ? 1.15 : 0.75
                )
        )
        .confirmationDialog("关闭 AI 防直连保护？", isPresented: $showDisableConfirm) {
            Button("关闭保护并恢复原节点", role: .destructive) {
                guardSvc.disableAndRestoreFailClosedGuard()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将停止自动切 REJECT 拦截，并把策略组恢复为您原先使用的节点。")
        }
    }

    // MARK: - 顶部标题与操作按钮

    private var headerRow: some View {
        HStack(alignment: .center, spacing: DS.Space.sm) {
            ZStack {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(statusColor.opacity(policy.isEnforcementEnabled ? 0.16 : 0.10))
                    .frame(width: 34, height: 34)
                Image(systemName: statusIcon)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(policy.isEnforcementEnabled ? statusColor : DS.Colors.download)
            }

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text("AI 出口门禁保护")
                        .font(.system(size: 14, weight: .semibold))

                    HStack(spacing: 4) {
                        Circle().fill(statusColor).frame(width: 6, height: 6)
                        Text(snap.state.statusLabel)
                            .font(.system(size: 10.5, weight: .semibold))
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2.5)
                    .background(statusColor.opacity(0.14), in: Capsule())
                    .foregroundStyle(statusColor)
                }

                Text("直接守护你现有的 Clash 策略组，不改分流规则；出口不符合下方任一条件立即切 REJECT 拒连")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 12)

            actionButtons
        }
    }

    @ViewBuilder
    private var actionButtons: some View {
        if guardSvc.isMutatingGuardInfrastructure {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("正在配置…")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(DS.Colors.subtleFill(colorScheme), in: Capsule())
        } else if !policy.isEnforcementEnabled {
            Button {
                guardSvc.enableFailClosedGuard()
            } label: {
                Label("一键开启保护", systemImage: "lock.shield.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .padding(.horizontal, 4)
            }
            .buttonStyle(.borderedProminent)
            .tint(DS.Colors.download)
            .controlSize(.regular)
            .dsPointingHand()
        } else {
            HStack(spacing: 6) {
                if snap.intent == .manualHold {
                    Button {
                        guardSvc.releaseManualNodeSwitchHold()
                    } label: {
                        Label("验证并恢复放行", systemImage: "checkmark.shield")
                            .font(.system(size: 11.5, weight: .semibold))
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(DS.Colors.statusNormal)
                    .controlSize(.small)
                    .dsPointingHand()
                } else {
                    Button {
                        guardSvc.beginManualNodeSwitchHold()
                    } label: {
                        Label("换节点前锁定", systemImage: "hand.raised.fill")
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .tint(DS.Colors.statusNotice)
                    .controlSize(.small)
                    .help("零首包换节点：先切 REJECT 断流，切完节点再点恢复")
                    .dsPointingHand()
                }

                Button {
                    guardSvc.triggerGuardRevalidateNow()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11.5, weight: .medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("立即复测出口合规性")
                .dsPointingHand()

                Button {
                    showDisableConfirm = true
                } label: {
                    Text("关闭保护")
                        .font(.system(size: 11))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .dsPointingHand()
            }
        }
    }

    // MARK: - 1. 守护的现有 Clash 策略组

    private var targetGroupSelectorRow: some View {
        HStack(spacing: DS.Space.sm) {
            Text("守护策略组")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.secondary)

            if !runtime.availableSelectableGroups.isEmpty {
                Menu {
                    ForEach(runtime.availableSelectableGroups) { g in
                        Button {
                            var p = policy
                            p.guardedGroupName = g.name
                            guardSvc.updateGuardPolicy(p)
                            guardSvc.refreshGuardRuntimeGroups()
                        } label: {
                            HStack {
                                Text(g.name)
                                if g.name == selectedGroupName {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Text(selectedGroupName.isEmpty ? "自动选择 AI 组" : selectedGroupName)
                            .font(.system(size: 11.5, weight: .semibold))
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4.5)
                    .background(
                        (colorScheme == .dark ? Color.white.opacity(0.07) : Color.black.opacity(0.05)),
                        in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(DS.Colors.cardBorder(colorScheme).opacity(0.7), lineWidth: 0.7)
                    )
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .dsPointingHand()
            } else {
                Text(selectedGroupName.isEmpty ? "未检测到 Clash 策略组" : selectedGroupName)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.secondary)
            }

            if !currentActiveNode.isEmpty {
                Text("当前节点：\(currentActiveNode)")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Button {
                guardSvc.refreshGuardRuntimeGroups()
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("立即从 Clash 刷新策略组与当前节点名称")
            .dsPointingHand()

            Spacer()

            if runtime.hasGuardedGroup {
                if runtime.guardedGroupHasReject {
                    summaryChip("已支持 REJECT · 零改配置", tint: DS.Colors.statusNormal)
                } else {
                    summaryChip("开启时仅给该组补 REJECT 选项", tint: DS.Colors.statusNotice)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
            (colorScheme == .dark ? Color.white.opacity(0.03) : Color.black.opacity(0.025)),
            in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
        )
    }

    // MARK: - 2. 三项自由组合的放行条件（节点 / 出口 IP / 国家地区）

    private var granularityRulesGrid: some View {
        HStack(spacing: DS.Space.sm) {
            // 粒度 1：按指定节点
            ruleTile(
                isOn: Binding(
                    get: { policy.enforceAllowedNodes },
                    set: { on in
                        var p = policy
                        p.enforceAllowedNodes = on
                        if on && p.allowedNodes.isEmpty && !currentActiveNode.isEmpty {
                            p.allowedNodes = [currentActiveNode]
                        }
                        guardSvc.updateGuardPolicy(p)
                    }
                ),
                title: "指定节点",
                valueText: policy.allowedNodes.isEmpty
                    ? "未锁定节点"
                    : policy.allowedNodes.joined(separator: "、"),
                actionTitle: "锁定当前节点",
                actionDisabled: currentActiveNode.isEmpty
            ) {
                var p = policy
                p.enforceAllowedNodes = true
                p.allowedNodes = [currentActiveNode]
                guardSvc.updateGuardPolicy(p)
            }

            // 粒度 2：按指定出口 IP
            ruleTile(
                isOn: Binding(
                    get: { policy.isStrictStickyIPEnabled },
                    set: { on in
                        var p = policy
                        p.isStrictStickyIPEnabled = on
                        if on && p.strictStickyIP.isEmpty && !currentObservedIP.isEmpty {
                            p.strictStickyIP = currentObservedIP
                        }
                        guardSvc.updateGuardPolicy(p)
                    }
                ),
                title: "指定出口 IP",
                valueText: policy.strictStickyIP.isEmpty
                    ? "未锁定 IP"
                    : maskIP(policy.strictStickyIP),
                actionTitle: "锁定当前 IP",
                actionDisabled: currentObservedIP.isEmpty
            ) {
                var p = policy
                p.isStrictStickyIPEnabled = true
                p.strictStickyIP = currentObservedIP
                guardSvc.updateGuardPolicy(p)
            }

            // 粒度 3：按国家/地区
            ruleTile(
                isOn: Binding(
                    get: { policy.enforceRegionPolicy },
                    set: { on in
                        var p = policy
                        p.enforceRegionPolicy = on
                        guardSvc.updateGuardPolicy(p)
                    }
                ),
                title: "指定地区",
                valueText: policy.regionPolicy.isAllowList
                    ? "仅允许 US/JP/SG 等白名单"
                    : "拒绝 CN/HK/MO/RU 等受限地区",
                actionTitle: policy.regionPolicy.isAllowList ? "切回黑名单" : "切换白名单",
                actionDisabled: false
            ) {
                var p = policy
                p.enforceRegionPolicy = true
                p.regionPolicy = p.regionPolicy.isAllowList
                    ? .denyList(AIGuardRegionPolicy.defaultDeniedRegions)
                    : .allowList(AIGuardRegionPolicy.defaultAllowedRegions)
                guardSvc.updateGuardPolicy(p)
            }
        }
    }

    private func ruleTile(
        isOn: Binding<Bool>,
        title: String,
        valueText: String,
        actionTitle: String,
        actionDisabled: Bool,
        onAction: @escaping () -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Toggle(isOn: isOn) {
                    Text(title)
                        .font(.system(size: 11.5, weight: .semibold))
                }
                .toggleStyle(.checkbox)
                .controlSize(.small)

                Spacer()

                Button(actionTitle, action: onAction)
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .disabled(actionDisabled)
                    .dsPointingHand()
            }

            Text(valueText)
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(isOn.wrappedValue ? Color.primary.opacity(0.85) : Color.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            isOn.wrappedValue
                ? DS.Colors.download.opacity(colorScheme == .dark ? 0.08 : 0.06)
                : (colorScheme == .dark ? Color.white.opacity(0.025) : Color.black.opacity(0.02)),
            in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
                .strokeBorder(
                    isOn.wrappedValue ? DS.Colors.download.opacity(0.35) : DS.Colors.cardBorder(colorScheme).opacity(0.5),
                    lineWidth: 0.7
                )
        )
    }

    // MARK: - 3. 运行态实时状态面板

    @ViewBuilder
    private var activeStatusPanel: some View {
        switch snap.state {
        case .protected(let verified):
            HStack(spacing: DS.Space.lg) {
                metricTile(
                    label: "已验证出口",
                    value: "\(NetworkDiagnosticsService.isoCountryFlag(verified.countryCode)) \(verified.countryCode) · \(maskIP(verified.primaryIP))",
                    accent: DS.Colors.statusNormal
                )
                metricTile(
                    label: "放行节点",
                    value: verified.candidateNode,
                    accent: .primary
                )
                metricTile(
                    label: "实时守护",
                    value: "每 2 秒核对「\(selectedGroupName)」· 不合规即切 REJECT",
                    accent: .secondary
                )
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(DS.Colors.statusNormal.opacity(0.08), in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
                    .strokeBorder(DS.Colors.statusNormal.opacity(0.25), lineWidth: 0.75)
            )

        case .blocked(let reason):
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Image(systemName: "hand.raised.fill")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(DS.Colors.statusNotice)
                    Text(reason.shortLabel)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(DS.Colors.statusNotice)
                    if let p = snap.lastProbe, p.isValid {
                        Text("· 实测 \(NetworkDiagnosticsService.isoCountryFlag(p.countryCode)) \(p.countryCode) (\(maskIP(p.observedIP)))")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                }
                Text(reason.detailText)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                if snap.lastCleanup.matchedCount > 0 || snap.lastCleanup.readFailed {
                    Text("存量连接处理：\(snap.lastCleanup.summaryText)")
                        .font(.system(size: 11))
                        .foregroundStyle(snap.lastCleanup.isClean ? .secondary : DS.Colors.statusAnomaly)
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(DS.Colors.statusNotice.opacity(0.09), in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
                    .strokeBorder(DS.Colors.statusNotice.opacity(0.3), lineWidth: 0.75)
            )

        case .enforcementLost(let loss):
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(DS.Colors.statusAnomaly)
                    Text("保护失效：\(loss.title)")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(DS.Colors.statusAnomaly)
                }
                Text(loss.detailText)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(DS.Colors.statusAnomaly.opacity(0.10), in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
                    .strokeBorder(DS.Colors.statusAnomaly.opacity(0.35), lineWidth: 0.75)
            )

        case .validating, .arming, .blocking, .allowing:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("已将「\(selectedGroupName)」切为 REJECT 拒绝连接，正在核验出口合规性…")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(DS.Colors.statusNotice.opacity(0.07), in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))

        default:
            EmptyView()
        }
    }

    // MARK: - 报错 / 操作反馈横幅

    private var feedbackBanner: some View {
        let tint = isLastMessageError ? DS.Colors.statusAnomaly : DS.Colors.statusNormal
        return HStack(spacing: 8) {
            Image(systemName: isLastMessageError ? "exclamationmark.circle.fill" : "checkmark.circle.fill")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(tint)
            Text(guardSvc.lastGuardOperationMessage)
                .font(.system(size: 11.5))
                .foregroundStyle(isLastMessageError ? tint : .secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            if isLastMessageError && !policy.isEnforcementEnabled {
                Button("重试") {
                    guardSvc.enableFailClosedGuard()
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .dsPointingHand()
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(tint.opacity(0.10), in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
                .strokeBorder(tint.opacity(0.3), lineWidth: 0.7)
        )
    }

    // MARK: - 4. 可折叠 CLI 本机强保护代理（绝对零首包兜底）

    private var cliProxyDisclosureRow: some View {
        Button {
            withAnimation(.easeInOut(duration: 0.16)) {
                showCLISettings.toggle()
            }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: showCLISettings ? "chevron.down" : "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 12)

                Text("终端 CLI 绝对防直连代理（推荐 Claude Code / Codex 开启）")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.primary.opacity(0.85))

                Spacer()

                if guardSvc.loopbackProxyStats.isListening {
                    summaryChip("127.0.0.1:\(guardSvc.loopbackProxyStats.listenPort) 运行中", tint: DS.Colors.statusNormal)
                } else {
                    summaryChip("未开启 · 点击展开")
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .dsPointingHand()
    }

    private var cliProxySettingsPanel: some View {
        HStack(spacing: DS.Space.sm) {
            Toggle(isOn: Binding(
                get: { policy.loopbackProxyEnabled },
                set: { on in
                    var p = policy
                    p.loopbackProxyEnabled = on
                    guardSvc.updateGuardPolicy(p)
                }
            )) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text("启用本机门禁代理")
                            .font(.system(size: 11.5, weight: .semibold))
                        Text(verbatim: "127.0.0.1:\(policy.loopbackProxyPort)")
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                        if guardSvc.loopbackProxyStats.isListening {
                            Text("已拦 \(guardSvc.loopbackProxyStats.blockedRequestCount) · 已放 \(guardSvc.loopbackProxyStats.allowedAIRequestCount)")
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(DS.Colors.statusNormal)
                        }
                    }
                    Text("不解密 HTTPS；每次建连前本地校验出口授权，即使 Clash 意外退出或 NetMeter 崩溃，终端也绝对零直连")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                }
            }
            .toggleStyle(.switch)
            .controlSize(.mini)

            Spacer()

            Button {
                guardSvc.bindClaudeCLIToLoopbackGuardProxy()
            } label: {
                Text("一键绑定 Claude CLI")
                    .font(.system(size: 11, weight: .medium))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .dsPointingHand()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            (colorScheme == .dark ? Color.white.opacity(0.03) : Color.black.opacity(0.025)),
            in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
        )
    }

    private func summaryChip(_ text: String, tint: Color = .secondary) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .medium))
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(
                (tint == .secondary ? (colorScheme == .dark ? Color.white.opacity(0.06) : Color.black.opacity(0.05)) : tint.opacity(0.14)),
                in: Capsule()
            )
            .foregroundStyle(tint)
    }

    private func metricTile(label: String, value: String, accent: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(accent)
                .lineLimit(1)
        }
    }
}
