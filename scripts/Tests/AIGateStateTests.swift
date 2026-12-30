import Foundation

// MARK: - AI Guard Fail-Closed State Machine & Policy Granularity Tests (S01–S14)

private final class MockGuardEnforcer: AIGuardEnforcing, @unchecked Sendable {
    private let lock = NSLock()
    var runtime = MihomoGuardRuntimeSnapshot(
        controllerAvailable: true,
        controllerIdentity: "mock:1",
        proxyMode: "rule",
        mixedPort: 7897,
        guardedGroupName: "🤖 AI 服务",
        hasGuardedGroup: true,
        guardedGroupHasReject: true,
        guardedGroupNow: "US-Node-1",
        guardedGroupAll: ["REJECT", "US-Node-1", "HK-Node-1"],
        availableSelectableGroups: [],
        hasCandidateGroup: false,
        hasGateGroup: false,
        candidateNow: "",
        candidateAll: [],
        gateNow: "",
        gateAll: [],
        candidateResolvedLeaf: "US-Node-1",
        candidateRouteSafety: .verifiedFixedProxy,
        routeFingerprint: "mock:1|🤖 AI 服务:US-Node-1->US-Node-1|VLESS",
        rulesIntegrityOK: true,
        rulesIntegrityDetail: "OK"
    )
    var rejectCalls = 0
    var allowedNodes: [String] = []
    var closeConnCalls = 0
    var failGateMutation = false

    func inspectRuntime(guardedGroupName: String, customHosts: [String]) async -> MihomoGuardRuntimeSnapshot {
        lock.withLock { runtime }
    }

    func setGroup(_ groupName: String, to targetName: String) async -> (result: AIGuardEnforcementResult, evidence: AIGuardEnforcementEvidence) {
        lock.withLock {
            if targetName.uppercased() == "REJECT" {
                rejectCalls += 1
                if failGateMutation {
                    return (.verificationFailed("mock readback mismatch"), .partial("still US-Node-1"))
                }
                runtime.guardedGroupNow = "REJECT"
                return (.verified, .rejectVerified)
            } else {
                if failGateMutation {
                    return (.verificationFailed("mock allow failed"), .unknown)
                }
                runtime.guardedGroupNow = targetName
                allowedNodes.append(targetName)
                return (.verified, .routeVerified(node: targetName))
            }
        }
    }

    func closeProtectedConnections(guardedGroupName: String, customHosts: [String]) async -> AIGuardConnectionCleanupResult {
        lock.withLock {
            closeConnCalls += 1
            return AIGuardConnectionCleanupResult(matchedCount: 2, closedCount: 2, remainingCount: 0, readFailed: false)
        }
    }
}

private final class MockCandidateProber: AICandidateExitProbing, @unchecked Sendable {
    private let lock = NSLock()
    var nextObservations: [AICandidateProbeObservation] = []
    var defaultObservation = AICandidateProbeObservation(observedIP: "104.28.1.2", countryCode: "US", source: "1.1.1.1", rttMs: 42, error: nil)
    var onProbe: (() -> Void)? = nil

    func probeCandidateExit(credentials: GuardListenerCredentials?, fallbackMixedPort: Int) async -> AICandidateProbeObservation {
        let (cb, obs) = lock.withLock { () -> ((() -> Void)?, AICandidateProbeObservation) in
            let c = onProbe
            let o = nextObservations.isEmpty ? defaultObservation : nextObservations.removeFirst()
            return (c, o)
        }
        cb?()
        return obs
    }
}

enum AIGateStateTests {
    static func run() async {
        // 1. Policy & Compliance Evaluator tests (Region, IP, and Node granularity)
        var policy = AIGuardPolicyConfig()
        expect(
            AIGuardComplianceEvaluator.evaluate(countryCode: "US", observedIP: "104.28.1.2", policy: policy) == nil,
            "US exit must pass default denyList policy"
        )
        if case .cnExitDetected = AIGuardComplianceEvaluator.evaluate(countryCode: "CN", observedIP: "114.114.114.114", policy: policy) {
            expect(true, "CN exit flagged as cnExitDetected")
        } else {
            expect(false, "CN exit must be flagged as cnExitDetected")
        }
        if case .restrictedRegion(let cc, _) = AIGuardComplianceEvaluator.evaluate(countryCode: "HK", observedIP: "43.1.2.3", policy: policy), cc == "HK" {
            expect(true, "HK exit blocked under default denyList")
        } else {
            expect(false, "HK exit must be blocked under default denyList")
        }
        expect(
            AIGuardComplianceEvaluator.evaluate(countryCode: "XX", observedIP: "1.2.3.4", policy: policy) != nil,
            "Unknown country code XX must fail closed"
        )
        expect(
            AIGuardComplianceEvaluator.evaluate(countryCode: "US", observedIP: "114.1.2.3", policy: policy, knownDirectCNIP: "114.1.2.3") != nil,
            "IP matching known direct CN IP must be blocked even if countryCode says US"
        )

        // Node-name granularity
        policy.enforceAllowedNodes = true
        policy.allowedNodes = ["US-DMIT-Res"]
        if case .nodeNotAllowed(let actual, _) = AIGuardComplianceEvaluator.evaluate(
            countryCode: "US", observedIP: "104.28.1.2", policy: policy, activeNodeName: "HK-01"
        ), actual == "HK-01" {
            expect(true, "Node not in allowedNodes must trigger .nodeNotAllowed")
        } else {
            expect(false, "Node not in allowedNodes must trigger .nodeNotAllowed")
        }
        expect(
            AIGuardComplianceEvaluator.evaluate(countryCode: "US", observedIP: "104.28.1.2", policy: policy, activeNodeName: "US-DMIT-Res") == nil,
            "Node in allowedNodes with compliant exit must pass"
        )
        policy.allowedNodes = ["DMIT → Verizon 🇺🇸 美国家宽 | 339.92GB"]
        expect(
            AIGuardComplianceEvaluator.evaluate(countryCode: "US", observedIP: "104.28.1.2", policy: policy, activeNodeName: "DMIT → Verizon 🇺🇸 美国家宽 | 334.62GB") == nil,
            "Node matching must ignore volatile trailing remaining-traffic suffix (| 334.62GB)"
        )

        // AllowList region policy
        policy.enforceAllowedNodes = false
        policy.regionPolicy = .allowList(["US", "JP"])
        expect(AIGuardComplianceEvaluator.evaluate(countryCode: "SG", observedIP: "1.2.3.4", policy: policy) != nil, "SG must be blocked when allowList is [US, JP]")
        expect(AIGuardComplianceEvaluator.evaluate(countryCode: "JP", observedIP: "1.2.3.4", policy: policy) == nil, "JP must pass when allowList is [US, JP]")

        // Strict sticky IP lock
        policy.regionPolicy = .defaultPolicy
        policy.isStrictStickyIPEnabled = true
        policy.strictStickyIP = "104.28.1.2"
        if case .stickyIPMismatch = AIGuardComplianceEvaluator.evaluate(countryCode: "US", observedIP: "104.28.9.9", policy: policy) {
            expect(true, "Strict sticky IP drift triggers stickyIPMismatch")
        } else {
            expect(false, "Strict sticky IP drift must trigger stickyIPMismatch")
        }

        // 2. State Machine: S01-S04 (initial fail-closed -> 2x US allows -> switch HK blocks)
        let fastTiming = AIGuardTimingPolicy(
            settleDelay: 0,
            confirmationInterval: 0,
            validEvidenceTTL: 60,
            routineRecheckInterval: 30,
            minimumBlockedDuration: 0,
            requiredSuccessCount: 2
        )
        let enforcer = MockGuardEnforcer()
        let prober = MockCandidateProber()
        let authBox = AIGuardAuthorizationBox()
        var coordPolicy = AIGuardPolicyConfig()
        coordPolicy.guardedGroupName = "🤖 AI 服务"
        let coord = AIGuardCoordinator(
            enforcer: enforcer,
            prober: prober,
            policy: coordPolicy,
            timing: fastTiming,
            authBox: authBox,
            credentialsProvider: { nil }
        )

        expect(!authBox.get().isCurrentlyValid(), "S01: Proxy authorization must start denied before enabling")

        // Enable -> closes group to REJECT first (zero first-packet), runs 2 probes, then allows US-Node-1
        await coord.enableAutomaticProtection()
        let snap1 = await coord.currentSnapshot()
        expect(enforcer.rejectCalls >= 1, "S01: Enabling must immediately close guarded group to REJECT before validating")
        expect(enforcer.closeConnCalls >= 1, "S01: Closing group must trigger protected connection reaper")
        if case .protected(let verified) = snap1.state {
            expect(verified.candidateNode == "US-Node-1" && verified.countryCode == "US", "S02: 2 compliant US probes must allow US-Node-1")
        } else {
            expect(false, "S02: Expected .protected state after 2 compliant US probes, got \(snap1.state)")
        }
        expect(authBox.get().isCurrentlyValid(), "S02: Local proxy authorization must be granted once protected")

        // S03: User switches guarded group to HK -> reconcile must trip to REJECT and NOT allow HK
        enforcer.runtime.guardedGroupNow = "HK-Node-1"
        enforcer.runtime.candidateResolvedLeaf = "HK-Node-1"
        prober.defaultObservation = AICandidateProbeObservation(observedIP: "43.132.1.1", countryCode: "HK", source: "1.1.1.1", rttMs: 25, error: nil)
        await coord.reconcileRuntime()
        let snap2 = await coord.currentSnapshot()
        if case .blocked(.restrictedRegion(let cc, _)) = snap2.state, cc == "HK" {
            expect(true, "S03: Switching to HK node must block with restrictedRegion(HK)")
        } else {
            expect(false, "S03: Expected .blocked(.restrictedRegion(HK)), got \(snap2.state)")
        }
        expect(enforcer.runtime.guardedGroupNow == "REJECT", "S03: Guarded group must be set to REJECT for HK node")
        expect(!authBox.get().isCurrentlyValid(), "S03: Local proxy auth must be revoked immediately when blocked")

        // S04: User switches back to US -> reconcile allows US-Node-1 again
        enforcer.runtime.guardedGroupNow = "US-Node-1"
        enforcer.runtime.candidateResolvedLeaf = "US-Node-1"
        prober.defaultObservation = AICandidateProbeObservation(observedIP: "104.28.1.2", countryCode: "US", source: "1.1.1.1", rttMs: 38, error: nil)
        await coord.reconcileRuntime()
        let snap3 = await coord.currentSnapshot()
        expect(snap3.state.isAllowingAI && enforcer.runtime.guardedGroupNow == "US-Node-1", "S04: Switching back to compliant US must restore protected state")

        // S09: Manual hold must NEVER auto-release even if exit is compliant US!
        await coord.beginManualHold()
        await coord.reconcileRuntime()
        let snapHold = await coord.currentSnapshot()
        expect(snapHold.intent == .manualHold && !snapHold.state.isAllowingAI && enforcer.runtime.guardedGroupNow == "REJECT", "S09: Manual hold must never auto-release on reconcile")

        // Release manual hold when exit is HK -> must refuse!
        prober.defaultObservation = AICandidateProbeObservation(observedIP: "43.132.1.1", countryCode: "HK", source: "1.1.1.1", rttMs: 20, error: nil)
        let badRelease = await coord.releaseManualHold()
        expect(!badRelease.allowed && enforcer.runtime.guardedGroupNow == "REJECT", "Manual hold release must refuse when exit is HK")

        // Release manual hold when exit is US -> must allow!
        prober.defaultObservation = AICandidateProbeObservation(observedIP: "104.28.1.2", countryCode: "US", source: "1.1.1.1", rttMs: 35, error: nil)
        let goodRelease = await coord.releaseManualHold()
        expect(goodRelease.allowed && enforcer.runtime.guardedGroupNow == "US-Node-1", "Manual hold release must allow when exit is compliant US")

        // C10: Mihomo switched to Direct mode -> must enter .enforcementLost
        enforcer.runtime.proxyMode = "direct"
        await coord.reconcileRuntime()
        let snapDirect = await coord.currentSnapshot()
        if case .enforcementLost(.unsupportedProxyMode) = snapDirect.state {
            expect(true, "C10: Mihomo Direct mode must enter .enforcementLost(.unsupportedProxyMode)")
        } else {
            expect(false, "C10: Expected .enforcementLost(.unsupportedProxyMode), got \(snapDirect.state)")
        }
        expect(!authBox.get().isCurrentlyValid(), "C10: Local proxy auth must be revoked when Mihomo enters Direct mode")
    }
}
