import Foundation

// MARK: - AI Guard Fail-Closed State Machine & Single Authoritative Coordinator (Direct Existing-Group Guarding)

struct AIGuardCoordinatorSnapshot: Equatable, Sendable {
    var intent: AIGuardIntent = .disabled
    var state: AIGuardState = .disabled
    var evidence: AIGuardEnforcementEvidence = .unavailable
    var policy: AIGuardPolicyConfig = AIGuardPolicyConfig()
    var lastRuntime: MihomoGuardRuntimeSnapshot = MihomoGuardRuntimeSnapshot()
    var lastProbe: AICandidateProbeObservation? = nil
    var lastCleanup: AIGuardConnectionCleanupResult = AIGuardConnectionCleanupResult()
    var rememberedSafeNode: String = ""
    var generation: UInt64 = 0
    var updatedAt: Date = Date()
}

/// Lock-protected fast authorization view consumed by Phase 2 AIGuardLoopbackProxy on every incoming connection
struct AIGuardProxyAuthorization: Equatable, Sendable {
    let isAllowed: Bool
    let reason: String
    let generation: UInt64
    let verifiedNode: String
    let expiresAt: Date?

    func isCurrentlyValid(now: Date = Date()) -> Bool {
        guard isAllowed else { return false }
        if let exp = expiresAt, now > exp {
            return false
        }
        return true
    }
}

final class AIGuardAuthorizationBox: @unchecked Sendable {
    private let lock = NSLock()
    private var auth = AIGuardProxyAuthorization(
        isAllowed: false,
        reason: "AI 出口保护尚未验证通过",
        generation: 0,
        verifiedNode: "",
        expiresAt: nil
    )

    func get() -> AIGuardProxyAuthorization {
        lock.withLock { auth }
    }

    func set(_ newAuth: AIGuardProxyAuthorization) {
        lock.withLock { auth = newAuth }
    }
}

actor AIGuardCoordinator {
    private let enforcer: any AIGuardEnforcing
    private let prober: any AICandidateExitProbing
    private let timing: AIGuardTimingPolicy
    private let authBox: AIGuardAuthorizationBox
    private var credentialsProvider: @Sendable () -> GuardListenerCredentials?
    private var onStateChange: (@Sendable (AIGuardCoordinatorSnapshot) -> Void)?
    private var onTripKillLocalTunnels: (@Sendable () -> Void)?

    private var intent: AIGuardIntent = .disabled
    private var state: AIGuardState = .disabled
    private var evidence: AIGuardEnforcementEvidence = .unavailable
    private var policy: AIGuardPolicyConfig
    private var lastRuntime = MihomoGuardRuntimeSnapshot()
    private var lastProbe: AICandidateProbeObservation? = nil
    private var lastCleanup = AIGuardConnectionCleanupResult()
    private var rememberedSafeNode: String = ""
    private var generation: UInt64 = 1
    private var knownDirectCNIP: String = ""
    private var blockedSince: Date? = nil
    private var lastSilentBlockedProbeAt: Date? = nil
    private var isReconciling: Bool = false
    private var activeValidationTask: Task<Void, Never>? = nil

    init(
        enforcer: any AIGuardEnforcing = MihomoGuardController(),
        prober: any AICandidateExitProbing = AICandidateExitProbe(),
        policy: AIGuardPolicyConfig = AIGuardPolicyConfig.load(),
        timing: AIGuardTimingPolicy = .default,
        authBox: AIGuardAuthorizationBox = AIGuardAuthorizationBox(),
        credentialsProvider: @escaping @Sendable () -> GuardListenerCredentials? = { MihomoConfigTransaction.loadCredentials() }
    ) {
        self.enforcer = enforcer
        self.prober = prober
        self.policy = policy
        self.timing = timing
        self.authBox = authBox
        self.credentialsProvider = credentialsProvider
    }

    func setCallbacks(
        onStateChange: @escaping @Sendable (AIGuardCoordinatorSnapshot) -> Void,
        onTripKillLocalTunnels: @escaping @Sendable () -> Void
    ) {
        self.onStateChange = onStateChange
        self.onTripKillLocalTunnels = onTripKillLocalTunnels
        publishSnapshot()
    }

    func currentSnapshot() -> AIGuardCoordinatorSnapshot {
        AIGuardCoordinatorSnapshot(
            intent: intent,
            state: state,
            evidence: evidence,
            policy: policy,
            lastRuntime: lastRuntime,
            lastProbe: lastProbe,
            lastCleanup: lastCleanup,
            rememberedSafeNode: rememberedSafeNode,
            generation: generation,
            updatedAt: Date()
        )
    }

    /// Passive read-only discovery of user's Clash groups (populates UI dropdown before enabling)
    func refreshRuntimeSnapshotOnly() async -> MihomoGuardRuntimeSnapshot {
        let runtime = await enforcer.inspectRuntime(
            guardedGroupName: policy.guardedGroupName,
            customHosts: policy.customProtectedHosts
        )
        lastRuntime = runtime
        if !runtime.guardedGroupNow.isEmpty && runtime.guardedGroupNow.uppercased() != "REJECT" {
            rememberedSafeNode = runtime.guardedGroupNow
        }
        publishSnapshot()
        return runtime
    }

    func updatePolicy(_ newPolicy: AIGuardPolicyConfig) async {
        let needsRevalidate = (newPolicy.guardedGroupName != policy.guardedGroupName)
            || (newPolicy.enforceAllowedNodes != policy.enforceAllowedNodes)
            || (newPolicy.allowedNodes != policy.allowedNodes)
            || (newPolicy.enforceRegionPolicy != policy.enforceRegionPolicy)
            || (newPolicy.regionPolicy != policy.regionPolicy)
            || (newPolicy.isStrictStickyIPEnabled != policy.isStrictStickyIPEnabled)
            || (newPolicy.strictStickyIP != policy.strictStickyIP)
            || (newPolicy.protectionMode != policy.protectionMode)
        policy = newPolicy
        publishSnapshot()

        if needsRevalidate && intent == .automatic {
            await tripAndRevalidate(reason: .networkChanged(reason: "保护策略已更新"))
        }
    }

    func updateKnownDirectCNIP(_ ip: String) {
        knownDirectCNIP = ip
    }

    // MARK: - Lifecycle Actions

    /// Arm automatic fail-closed protection on user's chosen existing group (zero first-packet on start!)
    func enableAutomaticProtection() async {
        activeValidationTask?.cancel()
        activeValidationTask = nil
        generation &+= 1
        intent = .automatic
        state = .arming
        policy.isEnforcementEnabled = true
        revokeLocalProxyAuthorization(reason: "正在建立 AI 防直连保护并核验出口")
        publishSnapshot()

        let preSnap = await enforcer.inspectRuntime(
            guardedGroupName: policy.guardedGroupName,
            customHosts: policy.customProtectedHosts
        )
        lastRuntime = preSnap
        if !preSnap.guardedGroupNow.isEmpty && preSnap.guardedGroupNow.uppercased() != "REJECT" {
            rememberedSafeNode = preSnap.guardedGroupNow
        }
        if policy.guardedGroupName.isEmpty && !preSnap.guardedGroupName.isEmpty {
            policy.guardedGroupName = preSnap.guardedGroupName
        }

        let closedOK = await enforceRejectAndReap(reason: .initialArming)
        guard closedOK else { return }

        await validateAndAllowIfCompliant(
            expectedGeneration: generation,
            candidateTargetNode: preferredCandidateNode(from: preSnap),
            skipSettleDelay: true
        )
    }

    /// Disable protection and optionally restore remembered node
    func disableProtection(restoreNode: Bool = true) async {
        activeValidationTask?.cancel()
        activeValidationTask = nil
        generation &+= 1
        let groupToRestore = activeGroupName(from: lastRuntime)
        let nodeToRestore = rememberedSafeNode
        intent = .disabled
        state = .disabled
        evidence = .unavailable
        policy.isEnforcementEnabled = false
        blockedSince = nil
        revokeLocalProxyAuthorization(reason: "AI 防直连保护未开启")
        publishSnapshot()

        if restoreNode, !groupToRestore.isEmpty, !nodeToRestore.isEmpty, nodeToRestore.uppercased() != "REJECT" {
            _ = await enforcer.setGroup(groupToRestore, to: nodeToRestore)
        }
    }

    /// Manual Hold (换节点前锁定): unconditionally switches guarded group -> REJECT, reaps connections, never auto-releases!
    func beginManualHold() async {
        activeValidationTask?.cancel()
        activeValidationTask = nil
        generation &+= 1
        intent = .manualHold
        revokeLocalProxyAuthorization(reason: "换节点手动锁定中，拒绝 AI 连接")

        let preSnap = await enforcer.inspectRuntime(
            guardedGroupName: policy.guardedGroupName,
            customHosts: policy.customProtectedHosts
        )
        if !preSnap.guardedGroupNow.isEmpty && preSnap.guardedGroupNow.uppercased() != "REJECT" {
            rememberedSafeNode = preSnap.guardedGroupNow
        }

        let closedOK = await enforceRejectAndReap(reason: .manualHold)
        if closedOK {
            state = .blocked(.manualHold)
            publishSnapshot()
        }
    }

    /// Release Manual Hold: ONLY allows if candidate node + exit pass all user-configured granularities!
    func releaseManualHold(targetNodeOverride: String? = nil) async -> (allowed: Bool, message: String) {
        guard intent == .manualHold else {
            return (true, "当前未处于手动锁定状态")
        }
        generation &+= 1
        let expectedGen = generation
        state = .validating(.manualHold)
        publishSnapshot()

        let runtime = await enforcer.inspectRuntime(
            guardedGroupName: policy.guardedGroupName,
            customHosts: policy.customProtectedHosts
        )
        lastRuntime = runtime
        if let loss = detectEnforcementLoss(runtime) {
            state = .enforcementLost(loss)
            revokeLocalProxyAuthorization(reason: loss.title)
            publishSnapshot()
            return (false, loss.detailText)
        }

        let candidateNode = targetNodeOverride ?? preferredCandidateNode(from: runtime)
        guard !candidateNode.isEmpty, candidateNode.uppercased() != "REJECT" else {
            let reason = AIGuardBlockReason.candidateInvalid(detail: "请先选择一个有效的代理节点")
            state = .blocked(reason)
            publishSnapshot()
            return (false, "当前未选定有效节点，仍保持阻断。")
        }

        // Check node-name granularity BEFORE any network call!
        if policy.enforceAllowedNodes && !policy.allowedNodes.isEmpty && !AIGuardComplianceEvaluator.nodeMatchesAllowedList(candidateNode, allowed: policy.allowedNodes) {
            let reason = AIGuardBlockReason.nodeNotAllowed(actual: candidateNode, allowed: policy.allowedNodes)
            state = .blocked(reason)
            publishSnapshot()
            return (false, reason.detailText)
        }

        let obs = await prober.probeCandidateExit(
            credentials: credentialsProvider(),
            fallbackMixedPort: runtime.mixedPort
        )
        lastProbe = obs
        guard generation == expectedGen else {
            return (false, "检测到环境变动，请重试")
        }
        guard obs.isValid else {
            let reason = AIGuardBlockReason.probeFailed(detail: obs.error ?? "出口探测失败")
            state = .blocked(reason)
            publishSnapshot()
            return (false, "未能确认出口状态（\(obs.error ?? "超时")），仍保持阻断。")
        }

        if let violation = AIGuardComplianceEvaluator.evaluate(
            countryCode: obs.countryCode,
            observedIP: obs.observedIP,
            policy: policy,
            knownDirectCNIP: knownDirectCNIP,
            activeNodeName: candidateNode
        ) {
            state = .blocked(violation)
            publishSnapshot()
            return (false, "\(violation.detailText) 请更换合规节点后再恢复。")
        }

        intent = .automatic
        rememberedSafeNode = candidateNode
        let verified = AIGuardVerifiedExit(
            generation: expectedGen,
            controllerIdentity: runtime.controllerIdentity,
            candidateNode: candidateNode,
            routeFingerprint: "\(runtime.controllerIdentity)|\(activeGroupName(from: runtime)):\(candidateNode)",
            observedIPv4: obs.observedIP.contains(":") ? nil : obs.observedIP,
            observedIPv6: obs.observedIP.contains(":") ? obs.observedIP : nil,
            countryCode: obs.countryCode,
            observedAt: Date(),
            evidenceSources: [obs.source]
        )
        let allowed = await promoteGroupToVerifiedExit(verified, groupName: activeGroupName(from: runtime))
        if allowed {
            return (true, "出口（\(obs.countryCode) · \(obs.observedIP) · \(candidateNode)）已通过核验并放行。")
        }
        return (false, "切换策略组放行失败，当前仍保持阻断。")
    }

    // MARK: - Event Triggers (Network, Node, Wake, Fast 2s Reconcile)

    func handleNetworkOrWakeChange(reason: String) async {
        guard intent != .disabled else { return }
        if intent == .manualHold {
            let obs = await prober.probeCandidateExit(
                credentials: credentialsProvider(),
                fallbackMixedPort: lastRuntime.mixedPort
            )
            lastProbe = obs
            publishSnapshot()
            return
        }
        if policy.protectionMode == .strict {
            await tripAndRevalidate(reason: .networkChanged(reason: reason))
        } else {
            let runtime = await enforcer.inspectRuntime(
                guardedGroupName: policy.guardedGroupName,
                customHosts: policy.customProtectedHosts
            )
            lastRuntime = runtime
            if let loss = detectEnforcementLoss(runtime) {
                await handleEnforcementLoss(loss)
                return
            }
            if case .protected(let existing) = state,
               runtime.effectiveGroupNow == existing.candidateNode {
                await revalidateKeepingCurrentOrTrip(existing: existing, runtime: runtime)
            } else {
                await tripAndRevalidate(reason: .networkChanged(reason: reason))
            }
        }
    }

    func handleRealRouteViolation(reason: AIGuardBlockReason) async {
        guard intent != .disabled else { return }
        await tripAndRevalidate(reason: reason)
    }

    /// Fast periodic runtime reconciliation (checks mode, rules, node drift, evidence TTL)
    func reconcileRuntime() async {
        guard intent != .disabled, !isReconciling else { return }
        isReconciling = true
        defer { isReconciling = false }

        let runtime = await enforcer.inspectRuntime(
            guardedGroupName: policy.guardedGroupName,
            customHosts: policy.customProtectedHosts
        )
        lastRuntime = runtime

        if let loss = detectEnforcementLoss(runtime) {
            await handleEnforcementLoss(loss)
            return
        }

        let currentNow = runtime.effectiveGroupNow
        if intent == .manualHold {
            if currentNow.uppercased() != "REJECT" {
                // User switched node in Clash UI while in manual hold: remember the new node for release, keep group REJECT!
                rememberedSafeNode = currentNow
                _ = await enforceRejectAndReap(reason: .manualHold)
            }
            return
        }

        switch state {
        case .protected(let verified):
            // 1. Node changed or drifted away from verified node!
            if currentNow != verified.candidateNode {
                if currentNow.uppercased() != "REJECT" {
                    rememberedSafeNode = currentNow
                }
                // Zero-cost node allowlist check first
                if policy.enforceAllowedNodes && !policy.allowedNodes.isEmpty && !AIGuardComplianceEvaluator.nodeMatchesAllowedList(currentNow, allowed: policy.allowedNodes) {
                    await tripAndRevalidate(reason: .nodeNotAllowed(actual: currentNow, allowed: policy.allowedNodes))
                    return
                }
                await tripAndRevalidate(reason: .nodeChanged(newNode: currentNow))
                return
            }
            // 2. Route safety degraded (e.g. switched to DIRECT / URLTest)
            if !runtime.candidateRouteSafety.isSafeForGate {
                await tripAndRevalidate(reason: .candidateInvalid(detail: runtime.candidateRouteSafety.description))
                return
            }
            // 3. Routine exit IP/country recheck on TTL
            let age = Date().timeIntervalSince(verified.observedAt)
            if age >= timing.routineRecheckInterval {
                await revalidateKeepingCurrentOrTrip(existing: verified, runtime: runtime)
            }

        case .blocked, .degraded, .enforcementLost:
            // If user selected a new candidate node in Clash UI (not REJECT), remember it & re-lock -> validate immediately
            if !currentNow.isEmpty && currentNow.uppercased() != "REJECT" {
                rememberedSafeNode = currentNow
                _ = await enforceRejectAndReap(reason: .nodeChanged(newNode: currentNow))
                await validateAndAllowIfCompliant(
                    expectedGeneration: generation,
                    candidateTargetNode: currentNow,
                    skipSettleDelay: true,
                    silentUI: false
                )
            } else if !rememberedSafeNode.isEmpty {
                // While staying calmly blocked (REJECT), probe silently every 15s WITHOUT flickering UI to `.validating` every 2s!
                let elapsed = lastSilentBlockedProbeAt.map { Date().timeIntervalSince($0) } ?? .infinity
                if elapsed >= 15.0 {
                    lastSilentBlockedProbeAt = Date()
                    await validateAndAllowIfCompliant(
                        expectedGeneration: generation,
                        candidateTargetNode: rememberedSafeNode,
                        skipSettleDelay: true,
                        silentUI: true
                    )
                }
            }

        default:
            break
        }
    }

    func triggerManualRevalidate() async {
        guard intent != .disabled else { return }
        if intent == .manualHold {
            let obs = await prober.probeCandidateExit(
                credentials: credentialsProvider(),
                fallbackMixedPort: lastRuntime.mixedPort
            )
            lastProbe = obs
            publishSnapshot()
            return
        }
        generation &+= 1
        let runtime = await enforcer.inspectRuntime(
            guardedGroupName: policy.guardedGroupName,
            customHosts: policy.customProtectedHosts
        )
        lastRuntime = runtime
        await validateAndAllowIfCompliant(
            expectedGeneration: generation,
            candidateTargetNode: preferredCandidateNode(from: runtime),
            skipSettleDelay: true
        )
    }

    // MARK: - Core Internal Transitions

    private func activeGroupName(from runtime: MihomoGuardRuntimeSnapshot) -> String {
        if !policy.guardedGroupName.isEmpty { return policy.guardedGroupName }
        if !runtime.effectiveGroupName.isEmpty { return runtime.effectiveGroupName }
        return AIGuardRuleCatalog.gateGroupName
    }

    private func preferredCandidateNode(from runtime: MihomoGuardRuntimeSnapshot) -> String {
        if !runtime.effectiveGroupNow.isEmpty && runtime.effectiveGroupNow.uppercased() != "REJECT" {
            return runtime.effectiveGroupNow
        }
        if !rememberedSafeNode.isEmpty && rememberedSafeNode.uppercased() != "REJECT" {
            return rememberedSafeNode
        }
        if policy.enforceAllowedNodes, let firstAllowed = policy.allowedNodes.first(where: { !$0.isEmpty }) {
            return firstAllowed
        }
        return runtime.guardedGroupAll.first(where: { $0.uppercased() != "REJECT" && $0.uppercased() != "DIRECT" }) ?? ""
    }

    private func tripAndRevalidate(reason: AIGuardBlockReason) async {
        activeValidationTask?.cancel()
        activeValidationTask = nil
        generation &+= 1
        let expectedGen = generation

        revokeLocalProxyAuthorization(reason: reason.shortLabel)
        let closedOK = await enforceRejectAndReap(reason: reason)
        guard closedOK, generation == expectedGen, intent == .automatic else { return }

        // If blocked due to disallowed node name, stay strictly blocked until user picks an allowed node
        if case .nodeNotAllowed = reason {
            return
        }

        await validateAndAllowIfCompliant(
            expectedGeneration: expectedGen,
            candidateTargetNode: preferredCandidateNode(from: lastRuntime),
            skipSettleDelay: false
        )
    }

    private func enforceRejectAndReap(reason: AIGuardBlockReason) async -> Bool {
        state = .blocking
        revokeLocalProxyAuthorization(reason: reason.shortLabel)
        onTripKillLocalTunnels?()
        publishSnapshot()

        let runtime = await enforcer.inspectRuntime(
            guardedGroupName: policy.guardedGroupName,
            customHosts: policy.customProtectedHosts
        )
        lastRuntime = runtime
        if let loss = detectEnforcementLoss(runtime) {
            await handleEnforcementLoss(loss)
            return false
        }

        let groupName = activeGroupName(from: runtime)
        let (res, ev) = await enforcer.setGroup(groupName, to: "REJECT")
        evidence = ev
        guard res.isVerified else {
            let lossReason: AIGuardEnforcementLossReason = {
                switch res {
                case .controllerUnavailable: return .controllerUnavailable
                case .partiallyApplied(let m), .verificationFailed(let m), .rollbackFailed(let m):
                    return .gatewayMutationFailed(m)
                case .verified:
                    return .gatewayMutationFailed("未知错误")
                }
            }()
            state = .enforcementLost(lossReason)
            publishSnapshot()
            return false
        }

        let cleanup = await enforcer.closeProtectedConnections(
            guardedGroupName: groupName,
            customHosts: policy.customProtectedHosts
        )
        lastCleanup = cleanup
        blockedSince = Date()
        state = .blocked(reason)
        publishSnapshot()
        return true
    }

    private func validateAndAllowIfCompliant(
        expectedGeneration: UInt64,
        candidateTargetNode: String,
        skipSettleDelay: Bool,
        silentUI: Bool = false
    ) async {
        guard intent == .automatic, generation == expectedGeneration else { return }

        if !skipSettleDelay && timing.settleDelay > 0 {
            try? await Task.sleep(nanoseconds: UInt64(timing.settleDelay * 1_000_000_000))
            guard !Task.isCancelled, generation == expectedGeneration, intent == .automatic else { return }
        }

        if !silentUI {
            let prevReason: AIGuardBlockReason? = {
                if case .blocked(let r) = state { return r }
                return nil
            }()
            state = .validating(prevReason)
            publishSnapshot()
        }

        let runtimeBefore = await enforcer.inspectRuntime(
            guardedGroupName: policy.guardedGroupName,
            customHosts: policy.customProtectedHosts
        )
        lastRuntime = runtimeBefore
        if let loss = detectEnforcementLoss(runtimeBefore) {
            await handleEnforcementLoss(loss)
            return
        }

        guard !candidateTargetNode.isEmpty, candidateTargetNode.uppercased() != "REJECT" else {
            state = .blocked(.candidateInvalid(detail: "未选定可用节点，已保持 REJECT"))
            publishSnapshot()
            return
        }

        // Fast zero-network check on node allowlist
        if policy.enforceAllowedNodes && !policy.allowedNodes.isEmpty && !AIGuardComplianceEvaluator.nodeMatchesAllowedList(candidateTargetNode, allowed: policy.allowedNodes) {
            state = .blocked(.nodeNotAllowed(actual: candidateTargetNode, allowed: policy.allowedNodes))
            publishSnapshot()
            return
        }

        let requiredRounds = max(1, timing.requiredSuccessCount)
        var lastGoodObs: AICandidateProbeObservation? = nil
        var sources: [String] = []

        for round in 0..<requiredRounds {
            if round > 0 && timing.confirmationInterval > 0 {
                try? await Task.sleep(nanoseconds: UInt64(timing.confirmationInterval * 1_000_000_000))
            }
            guard !Task.isCancelled, generation == expectedGeneration, intent == .automatic else { return }

            let obs = await prober.probeCandidateExit(
                credentials: credentialsProvider(),
                fallbackMixedPort: runtimeBefore.mixedPort
            )
            lastProbe = obs

            guard generation == expectedGeneration, intent == .automatic else { return }

            let runtimeAfter = await enforcer.inspectRuntime(
                guardedGroupName: policy.guardedGroupName,
                customHosts: policy.customProtectedHosts
            )
            lastRuntime = runtimeAfter
            if let loss = detectEnforcementLoss(runtimeAfter) {
                await handleEnforcementLoss(loss)
                return
            }

            // Detect mid-probe external node switch
            let nowAfter = runtimeAfter.effectiveGroupNow
            if !nowAfter.isEmpty && nowAfter.uppercased() != "REJECT" && nowAfter != candidateTargetNode {
                rememberedSafeNode = nowAfter
                state = .blocked(.nodeChanged(newNode: nowAfter))
                publishSnapshot()
                return
            }

            guard obs.isValid else {
                state = .blocked(.probeFailed(detail: obs.error ?? "出口探测失败"))
                publishSnapshot()
                return
            }

            if let violation = AIGuardComplianceEvaluator.evaluate(
                countryCode: obs.countryCode,
                observedIP: obs.observedIP,
                policy: policy,
                knownDirectCNIP: knownDirectCNIP,
                activeNodeName: candidateTargetNode
            ) {
                state = .blocked(violation)
                publishSnapshot()
                return
            }

            lastGoodObs = obs
            if !sources.contains(obs.source) { sources.append(obs.source) }
        }

        guard let goodObs = lastGoodObs, generation == expectedGeneration, intent == .automatic else { return }

        if let since = blockedSince {
            let elapsed = Date().timeIntervalSince(since)
            if elapsed < timing.minimumBlockedDuration {
                let rem = timing.minimumBlockedDuration - elapsed
                try? await Task.sleep(nanoseconds: UInt64(rem * 1_000_000_000))
                guard !Task.isCancelled, generation == expectedGeneration, intent == .automatic else { return }
            }
        }

        rememberedSafeNode = candidateTargetNode
        let groupName = activeGroupName(from: runtimeBefore)
        let verified = AIGuardVerifiedExit(
            generation: expectedGeneration,
            controllerIdentity: runtimeBefore.controllerIdentity,
            candidateNode: candidateTargetNode,
            routeFingerprint: "\(runtimeBefore.controllerIdentity)|\(groupName):\(candidateTargetNode)",
            observedIPv4: goodObs.observedIP.contains(":") ? nil : goodObs.observedIP,
            observedIPv6: goodObs.observedIP.contains(":") ? goodObs.observedIP : nil,
            countryCode: goodObs.countryCode,
            observedAt: Date(),
            evidenceSources: sources
        )
        _ = await promoteGroupToVerifiedExit(verified, groupName: groupName)
    }

    private func revalidateKeepingCurrentOrTrip(existing: AIGuardVerifiedExit, runtime: MihomoGuardRuntimeSnapshot) async {
        let expectedGen = generation
        let obs = await prober.probeCandidateExit(
            credentials: credentialsProvider(),
            fallbackMixedPort: runtime.mixedPort
        )
        lastProbe = obs
        guard generation == expectedGen, intent == .automatic else { return }

        if !obs.isValid {
            let age = Date().timeIntervalSince(existing.observedAt)
            if policy.protectionMode == .balanced && age < timing.validEvidenceTTL {
                return
            }
            await tripAndRevalidate(reason: .evidenceExpired)
            return
        }

        if let violation = AIGuardComplianceEvaluator.evaluate(
            countryCode: obs.countryCode,
            observedIP: obs.observedIP,
            policy: policy,
            knownDirectCNIP: knownDirectCNIP,
            activeNodeName: existing.candidateNode
        ) {
            await tripAndRevalidate(reason: violation)
            return
        }

        let refreshed = AIGuardVerifiedExit(
            generation: existing.generation,
            controllerIdentity: existing.controllerIdentity,
            candidateNode: existing.candidateNode,
            routeFingerprint: existing.routeFingerprint,
            observedIPv4: obs.observedIP.contains(":") ? existing.observedIPv4 : obs.observedIP,
            observedIPv6: obs.observedIP.contains(":") ? obs.observedIP : existing.observedIPv6,
            countryCode: obs.countryCode,
            observedAt: Date(),
            evidenceSources: Array(Set(existing.evidenceSources + [obs.source]))
        )
        state = .protected(refreshed)
        grantLocalProxyAuthorization(for: refreshed)
        publishSnapshot()
    }

    private func promoteGroupToVerifiedExit(_ verified: AIGuardVerifiedExit, groupName: String) async -> Bool {
        state = .allowing(node: verified.candidateNode)
        publishSnapshot()

        let (res, ev) = await enforcer.setGroup(groupName, to: verified.candidateNode)
        evidence = ev
        guard res.isVerified else {
            _ = await enforceRejectAndReap(reason: .probeFailed(detail: "策略组放行读回校验失败，已保持阻断"))
            return false
        }

        blockedSince = nil
        state = .protected(verified)
        grantLocalProxyAuthorization(for: verified)
        publishSnapshot()
        return true
    }

    private func handleEnforcementLoss(_ loss: AIGuardEnforcementLossReason) async {
        revokeLocalProxyAuthorization(reason: loss.title)
        onTripKillLocalTunnels?()
        evidence = .unavailable
        state = .enforcementLost(loss)
        publishSnapshot()
    }

    private func detectEnforcementLoss(_ runtime: MihomoGuardRuntimeSnapshot) -> AIGuardEnforcementLossReason? {
        guard runtime.controllerAvailable else {
            return .controllerUnavailable
        }
        guard runtime.isRuleMode else {
            return .unsupportedProxyMode(runtime.proxyMode.isEmpty ? "未知" : runtime.proxyMode)
        }
        let hasTarget = runtime.hasGuardedGroup || (runtime.hasCandidateGroup && runtime.hasGateGroup)
        guard hasTarget else {
            let name = policy.guardedGroupName.isEmpty ? "AI 策略组" : policy.guardedGroupName
            return .missingInfrastructure("未在 Mihomo 运行态找到策略组「\(name)」")
        }
        if runtime.hasGuardedGroup && !runtime.guardedGroupHasReject && !runtime.hasGateGroup {
            return .missingInfrastructure("策略组「\(runtime.guardedGroupName)」不含 REJECT 选项，请先点击「为该组补充 REJECT」")
        }
        guard runtime.rulesIntegrityOK else {
            return .rulesIntegrityBroken(runtime.rulesIntegrityDetail)
        }
        return nil
    }

    private func grantLocalProxyAuthorization(for verified: AIGuardVerifiedExit) {
        let ttl = max(timing.validEvidenceTTL, 30.0)
        authBox.set(AIGuardProxyAuthorization(
            isAllowed: true,
            reason: "已验证出口 \(verified.countryCode) · \(verified.primaryIP)",
            generation: verified.generation,
            verifiedNode: verified.candidateNode,
            expiresAt: verified.observedAt.addingTimeInterval(ttl)
        ))
    }

    private func revokeLocalProxyAuthorization(reason: String) {
        authBox.set(AIGuardProxyAuthorization(
            isAllowed: false,
            reason: reason,
            generation: generation,
            verifiedNode: "",
            expiresAt: nil
        ))
    }

    private func publishSnapshot() {
        let snap = currentSnapshot()
        onStateChange?(snap)
    }
}
