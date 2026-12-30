import Foundation

// MARK: - Mihomo Controller Safety, Rule Integrity, Reaper & Config Transaction Tests (C01–C14)

enum AIGateControllerTests {
    static func run() async {
        // 1. Candidate Route Safety Resolution (C06-C09)
        let proxiesMap: [String: [String: Any]] = [
            "Leaf-US": ["type": "VLESS"],
            "Group-Direct": ["type": "Selector", "now": "DIRECT", "all": ["DIRECT", "Leaf-US"]],
            "Group-Pass": ["type": "Selector", "now": "PASS", "all": ["PASS"]],
            "Group-Compatible": ["type": "Selector", "now": "COMPATIBLE", "all": ["COMPATIBLE"]],
            "Group-URLTest": ["type": "URLTest", "now": "Leaf-US", "all": ["Leaf-US"]],
            "Group-CycleA": ["type": "Selector", "now": "Group-CycleB", "all": ["Group-CycleB"]],
            "Group-CycleB": ["type": "Selector", "now": "Group-CycleA", "all": ["Group-CycleA"]],
            "Group-Good": ["type": "Selector", "now": "Leaf-US", "all": ["Leaf-US"]],
        ]

        expect(MihomoGuardController.resolveCandidateSafety(startName: "Leaf-US", proxiesMap: proxiesMap).safety == .verifiedFixedProxy, "Fixed VLESS leaf must be verifiedFixedProxy")
        expect(MihomoGuardController.resolveCandidateSafety(startName: "Group-Good", proxiesMap: proxiesMap).safety == .verifiedFixedProxy, "Selector pointing to fixed leaf must resolve to verifiedFixedProxy")
        expect(MihomoGuardController.resolveCandidateSafety(startName: "Group-Direct", proxiesMap: proxiesMap).safety == .reachableDirect, "C06: Nested DIRECT must be rejected as reachableDirect")
        expect(MihomoGuardController.resolveCandidateSafety(startName: "Group-Pass", proxiesMap: proxiesMap).safety == .passThrough, "C07: PASS must be rejected as passThrough")
        expect(MihomoGuardController.resolveCandidateSafety(startName: "Group-Compatible", proxiesMap: proxiesMap).safety == .passThrough, "C07: COMPATIBLE must be rejected as passThrough")
        expect(MihomoGuardController.resolveCandidateSafety(startName: "Group-URLTest", proxiesMap: proxiesMap).safety == .dynamicSelection, "C09: URLTest dynamic group must not be allowed as fixed gate leaf")
        expect(MihomoGuardController.resolveCandidateSafety(startName: "Group-CycleA", proxiesMap: proxiesMap).safety == .cyclicDependency, "Cyclic selector group must be rejected as cyclicDependency")
        expect(MihomoGuardController.resolveCandidateSafety(startName: "NonExistent", proxiesMap: proxiesMap).safety == .unresolvedDependency, "Missing node must be unresolvedDependency")

        // Provider-backed leaf node merge (must NOT misclassify provider node as unresolvedDependency!)
        var mergedMap = proxiesMap
        let providerJSON = """
        {"providers":{"apw-DMIT":{"proxies":[{"name":"APW·DMIT|Verizon-US","type":"Shadowsocks","udp":true}]}}}
        """
        MihomoGuardController.mergeProviderProxies(from: Data(providerJSON.utf8), into: &mergedMap)
        expect(
            MihomoGuardController.resolveCandidateSafety(startName: "APW·DMIT|Verizon-US", proxiesMap: mergedMap).safety == .verifiedFixedProxy,
            "Provider-backed leaf node merged from /providers/proxies must resolve as .verifiedFixedProxy"
        )

        // 2. Rules Integrity Verification (C04-C05)
        let goodRules: [[String: Any]] = [
            ["type": "DOMAIN-SUFFIX", "payload": "anthropic.com", "proxy": "NM-AI-GATE"],
            ["type": "DOMAIN-SUFFIX", "payload": "claude.ai", "proxy": "NM-AI-GATE"],
            ["type": "DOMAIN-SUFFIX", "payload": "openai.com", "proxy": "NM-AI-GATE"],
            ["type": "DOMAIN-SUFFIX", "payload": "chatgpt.com", "proxy": "NM-AI-GATE"],
            ["type": "MATCH", "payload": "", "proxy": "DIRECT"],
        ]
        expect(MihomoGuardController.verifyRulesIntegrity(rulesArr: goodRules).ok, "Complete rules before MATCH must pass integrity check")

        let bypassedRules: [[String: Any]] = [
            ["type": "DOMAIN-SUFFIX", "payload": "anthropic.com", "proxy": "DIRECT"],
            ["type": "DOMAIN-SUFFIX", "payload": "claude.ai", "proxy": "NM-AI-GATE"],
            ["type": "DOMAIN-SUFFIX", "payload": "openai.com", "proxy": "NM-AI-GATE"],
            ["type": "DOMAIN-SUFFIX", "payload": "chatgpt.com", "proxy": "NM-AI-GATE"],
        ]
        expect(!MihomoGuardController.verifyRulesIntegrity(rulesArr: bypassedRules).ok, "C05: DIRECT rule preceding NM-AI-GATE must fail integrity check")

        let disabledRule: [[String: Any]] = [
            ["type": "DOMAIN-SUFFIX", "payload": "anthropic.com", "proxy": "NM-AI-GATE", "extra": ["disabled": true]],
            ["type": "DOMAIN-SUFFIX", "payload": "claude.ai", "proxy": "NM-AI-GATE"],
            ["type": "DOMAIN-SUFFIX", "payload": "openai.com", "proxy": "NM-AI-GATE"],
            ["type": "DOMAIN-SUFFIX", "payload": "chatgpt.com", "proxy": "NM-AI-GATE"],
            ["type": "MATCH", "payload": "", "proxy": "DIRECT"],
        ]
        expect(!MihomoGuardController.verifyRulesIntegrity(rulesArr: disabledRule).ok, "C04: Disabled NM-AI-GATE rule must fail integrity check")

        // 3. Connection Reaper Matching
        let connJSON = """
        {
          "connections": [
            {"id":"c1","metadata":{"host":"api.anthropic.com","process":"Google Chrome","inboundName":"mixed"},"chains":["US-1","NM-AI-GATE"],"rule":"DOMAIN-SUFFIX","rulePayload":"anthropic.com"},
            {"id":"c2","metadata":{"host":"example.com","process":"NetMeter","inboundName":"nm-ai"},"chains":["US-1"],"rule":"","rulePayload":""},
            {"id":"c3","metadata":{"host":"github.com","process":"git","inboundName":"mixed"},"chains":["US-1","Proxy"],"rule":"DOMAIN-SUFFIX","rulePayload":"github.com"},
            {"id":"c4","metadata":{"host":"","sniffHost":"chatgpt.com","process":"Safari","inboundName":"tun"},"chains":["US-1"],"rule":"MATCH","rulePayload":""}
          ]
        }
        """
        let parsedConns = AIConnectionReaper.parseConnections(from: Data(connJSON.utf8)) ?? []
        expect(parsedConns.count == 4, "Connection reaper must parse all 4 connections")
        let matchedIDs = parsedConns.filter { AIConnectionReaper.matchesProtectedAI($0) }.map(\.id)
        expect(matchedIDs == ["c1", "c2", "c4"], "Connection reaper must match AI host, nm-ai inbound, and sniffHost while skipping github.com (got \(matchedIDs))")

        // 4. Config Transaction YAML & Script Injection / Clean Uninstall Idempotency
        let creds = GuardListenerCredentials.generateNew(probePort: 17891, aiPort: 17892)
        let sampleRuntimeYAML = """
        mixed-port: 7897
        mode: rule
        proxy-providers:
          apw-DMIT:
            type: http
            url: https://example.com/sub
        proxies:
          - name: Leaf-US
            type: socks5
            server: 127.0.0.1
            port: 1080
        proxy-groups:
          - name: Proxy
            type: select
            proxies:
              - Leaf-US
        listeners:
          - name: existing-listener
            type: http
            port: 7899
            listen: 127.0.0.1
        rules: [
          "MATCH,DIRECT"
        ]
        """
        let providers = MihomoConfigTransaction.extractProviderNames(fromYAML: sampleRuntimeYAML)
        expect(providers == ["apw-DMIT"], "Must extract proxy-provider name apw-DMIT")

        let injectedOnce = MihomoConfigTransaction.injectGuardIntoRuntimeYAML(
            yaml: sampleRuntimeYAML,
            creds: creds,
            providerNames: providers,
            hasTopLevelProxies: true,
            customHosts: ["my-ai.example.com"]
        )
        let injectedTwice = MihomoConfigTransaction.injectGuardIntoRuntimeYAML(
            yaml: injectedOnce,
            creds: creds,
            providerNames: providers,
            hasTopLevelProxies: true,
            customHosts: ["my-ai.example.com"]
        )
        expect(injectedOnce == injectedTwice, "YAML guard injection must be strictly idempotent")
        expect(injectedOnce.contains("existing-listener"), "Injection must preserve existing user listeners")
        expect(injectedOnce.contains("NM-AI-CANDIDATE") && injectedOnce.contains("NM-AI-GATE"), "Injection must add both NM-AI-CANDIDATE and NM-AI-GATE")
        expect(injectedOnce.contains("empty-fallback: REJECT"), "Groups must explicitly set empty-fallback: REJECT")
        expect(injectedOnce.contains("my-ai.example.com"), "Custom protected host must be included in rules")
        expect(!injectedOnce.contains("exclude-type: \"Reject\""), "Must never exclude Reject type from group")

        let cleanedYAML = MihomoConfigTransaction.removeGuardBlocksFromYAML(injectedOnce)
        expect(!cleanedYAML.contains("NM-AI-GATE") && !cleanedYAML.contains("nm-probe") && cleanedYAML.contains("existing-listener"), "Clean uninstall must remove all managed blocks while keeping user listeners")

        // Script wrapper idempotency + clean unwrap
        let origJS = "function main(config) {\n  if (!config) return config;\n  return config;\n}\n"
        let wrapped1 = MihomoConfigTransaction.wrapVergeScriptJS(originalJS: origJS, creds: creds, providerNames: ["apw-DMIT"], hasTopLevelProxies: true, customHosts: [])
        let wrapped2 = MihomoConfigTransaction.wrapVergeScriptJS(originalJS: wrapped1, creds: creds, providerNames: ["apw-DMIT"], hasTopLevelProxies: true, customHosts: [])
        expect(wrapped1 == wrapped2, "Verge JS script wrapper must be strictly idempotent")
        let unwrapped = MihomoConfigTransaction.unwrapVergeScriptJS(wrapped1)
        expect(unwrapped.trimmingCharacters(in: .whitespacesAndNewlines) == origJS.trimmingCharacters(in: .whitespacesAndNewlines), "Unwrapping Verge JS script must restore original script cleanly")

        // 4b. Surgical existing-group REJECT injection (must NOT touch other groups or rules!)
        let userRealStyleYAML = """
        proxy-groups:
        - name: 🚀 节点选择
          type: select
          proxies:
          - DIRECT
        - empty-fallback: REJECT
          exclude-type: Direct|Reject|RejectDrop|Pass|Compatible
          filter: ^APW·DMIT
          name: 🤖 AI 服务
          type: select
          use:
          - apw-DMIT
        - name: 🐙 GitHub
          proxies:
          - 🚀 节点选择
        rules:
        - DOMAIN-SUFFIX,claude.ai,🤖 AI 服务
        """
        let patchedGroupYAML = MihomoConfigTransaction.injectRejectOptionIntoGroupYAML(yaml: userRealStyleYAML, groupName: "🤖 AI 服务")
        expect(patchedGroupYAML.contains("exclude-type: Direct|RejectDrop|Pass|Compatible"), "Surgical patch must remove Reject from exclude-type while keeping RejectDrop")
        expect(patchedGroupYAML.contains("- REJECT"), "Surgical patch must add - REJECT under 🤖 AI 服务 proxies")
        expect(patchedGroupYAML.contains("- DOMAIN-SUFFIX,claude.ai,🤖 AI 服务"), "Surgical patch must leave user's routing rules untouched")
        expect(patchedGroupYAML.contains("name: 🐙 GitHub"), "Surgical patch must preserve neighboring proxy groups")

        let gWrap1 = MihomoConfigTransaction.wrapVergeScriptForGroupReject(originalJS: origJS, groupName: "🤖 AI 服务")
        let gWrap2 = MihomoConfigTransaction.wrapVergeScriptForGroupReject(originalJS: gWrap1, groupName: "🤖 AI 服务")
        expect(gWrap1 == gWrap2, "Group-REJECT Verge script wrapper must be strictly idempotent")

        // 5. Optional Real Isolated Mihomo Syntax Validation (NETMETER_MIHOMO_E2E=1)
        if ProcessInfo.processInfo.environment["NETMETER_MIHOMO_E2E"] == "1" {
            let bin = "/Applications/Clash Verge.app/Contents/MacOS/verge-mihomo"
            if FileManager.default.isExecutableFile(atPath: bin) {
                let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("nm-mihomo-e2e-\(UUID().uuidString)", isDirectory: true)
                try? FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
                defer { try? FileManager.default.removeItem(at: tmpDir) }

                let e2eYAML = """
                mixed-port: 0
                mode: rule
                allow-lan: false
                proxies:
                  - name: Mock-US
                    type: http
                    server: 127.0.0.1
                    port: 19991
                  - name: Mock-HK
                    type: http
                    server: 127.0.0.1
                    port: 19992
                proxy-groups:
                  - name: Proxy
                    type: select
                    proxies:
                      - Mock-US
                      - Mock-HK
                rules:
                  - MATCH,DIRECT
                """
                let injectedE2E = MihomoConfigTransaction.injectGuardIntoRuntimeYAML(
                    yaml: e2eYAML,
                    creds: creds,
                    providerNames: [],
                    hasTopLevelProxies: true,
                    customHosts: []
                )
                let cfgURL = tmpDir.appendingPathComponent("config.yaml")
                try? Data(injectedE2E.utf8).write(to: cfgURL)
                let out = SafeProcessRunner.run(
                    executable: bin,
                    arguments: ["-t", "-d", tmpDir.path, "-f", cfgURL.path],
                    environment: ["PATH": "/usr/bin:/bin"],
                    timeout: 6.0,
                    maxStdoutBytes: 64 * 1024
                )
                expect(out != nil && !out!.timedOut && out!.status == 0, "E2E: Real verge-mihomo -t must accept generated dual-group + dual-listener config (out: \(String(decoding: out?.stdout ?? Data(), as: UTF8.self)))")
            }
        }
    }
}
