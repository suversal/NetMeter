import Foundation
import Network

// MARK: - Phase 2 Local Loopback Guard Proxy Tests

enum AIGuardProxyTests {
    static func run() async {
        // 1. Pure request parser & host classifier tests
        let connectReq = Data("CONNECT api.anthropic.com:443 HTTP/1.1\r\nHost: api.anthropic.com:443\r\n\r\n".utf8)
        let parsedConnect = AIGuardLoopbackProxy.parseInitialHTTPRequest(connectReq)
        expect(parsedConnect?.isConnect == true && parsedConnect?.targetHost == "api.anthropic.com" && parsedConnect?.targetPort == 443, "Must parse CONNECT api.anthropic.com:443")

        let plainHTTP = Data("GET http://api.openai.com/v1/models HTTP/1.1\r\nHost: api.openai.com\r\n\r\n".utf8)
        let parsedPlain = AIGuardLoopbackProxy.parseInitialHTTPRequest(plainHTTP)
        expect(parsedPlain?.isConnect == false && parsedPlain?.targetHost == "api.openai.com" && parsedPlain?.targetPort == 80, "Must parse plain HTTP proxy request")

        expect(AIGuardLoopbackProxy.shouldEnforceAIGate(host: "api.anthropic.com", customHosts: [], strictBlockRawIPs: true), "api.anthropic.com must be gated")
        expect(AIGuardLoopbackProxy.shouldEnforceAIGate(host: "chatgpt.com", customHosts: [], strictBlockRawIPs: true), "chatgpt.com must be gated")
        expect(AIGuardLoopbackProxy.shouldEnforceAIGate(host: "api2.cursor.sh", customHosts: [], strictBlockRawIPs: true), "api2.cursor.sh must be gated")
        expect(AIGuardLoopbackProxy.shouldEnforceAIGate(host: "custom-llm.internal", customHosts: ["custom-llm.internal"], strictBlockRawIPs: true), "Custom protected host must be gated")
        expect(AIGuardLoopbackProxy.shouldEnforceAIGate(host: "104.18.1.2", customHosts: [], strictBlockRawIPs: true), "Public IP literal must be gated in strict mode")
        expect(!AIGuardLoopbackProxy.shouldEnforceAIGate(host: "192.168.1.10", customHosts: [], strictBlockRawIPs: true), "LAN IP must not be gated as overseas AI")
        expect(!AIGuardLoopbackProxy.shouldEnforceAIGate(host: "registry.npmjs.org", customHosts: [], strictBlockRawIPs: true), "registry.npmjs.org must pass through normal upstream")

        // 2. Live loopback socket tests (blocked AI -> 403, allowed AI -> forwarded with auth, non-AI -> normal upstream, expired TTL -> 403)
        let aiUpstream = try? MockLoopbackHTTPServer(responseBody: "AI-UPSTREAM-OK")
        let normalUpstream = try? MockLoopbackHTTPServer(responseBody: "NORMAL-UPSTREAM-OK")
        guard let aiUp = aiUpstream, let normUp = normalUpstream else {
            expect(false, "Failed to start mock loopback upstream servers")
            return
        }
        defer {
            aiUp.stop()
            normUp.stop()
        }

        let authBox = AIGuardAuthorizationBox()
        let proxyPort = findFreeLoopbackPort()
        let proxy = AIGuardLoopbackProxy(
            authBox: authBox,
            config: AIGuardLoopbackProxyConfig(
                listenPort: proxyPort,
                aiUpstreamPort: aiUp.port,
                aiUpstreamUsername: "nmai",
                aiUpstreamPassword: "secret-test-pass",
                normalUpstreamPort: normUp.port,
                customProtectedHosts: [],
                strictBlockRawIPs: true
            )
        )
        expect(proxy.start(), "Loopback guard proxy must start on port \(proxyPort)")
        defer { proxy.stop() }
        try? await Task.sleep(nanoseconds: 150_000_000)

        // 2a. Unverified state: AI CONNECT must be rejected with 403 + X-NetMeter-AI-Guard: blocked
        let blockedResp = await sendRawTCP(
            port: proxyPort,
            payload: "CONNECT api.anthropic.com:443 HTTP/1.1\r\nHost: api.anthropic.com:443\r\n\r\n"
        )
        expect(blockedResp.contains("403 Forbidden") && blockedResp.contains("X-NetMeter-AI-Guard: blocked"), "Blocked AI CONNECT must return 403 Forbidden (got: \(blockedResp.prefix(120)))")

        // 2b. Even while AI is blocked, non-AI npmjs request must forward to normal upstream
        let npmResp = await sendRawTCP(
            port: proxyPort,
            payload: "CONNECT registry.npmjs.org:443 HTTP/1.1\r\nHost: registry.npmjs.org:443\r\n\r\n"
        )
        expect(npmResp.contains("NORMAL-UPSTREAM-OK"), "Non-AI request must still route through normal upstream while AI is blocked (got: \(npmResp.prefix(120)))")

        // 2c. Grant valid authorization -> AI CONNECT must forward to AI upstream with Proxy-Authorization
        authBox.set(AIGuardProxyAuthorization(
            isAllowed: true,
            reason: "US verified",
            generation: 1,
            verifiedNode: "US-1",
            expiresAt: Date().addingTimeInterval(60)
        ))
        let allowedResp = await sendRawTCP(
            port: proxyPort,
            payload: "CONNECT api.anthropic.com:443 HTTP/1.1\r\nHost: api.anthropic.com:443\r\n\r\n"
        )
        expect(allowedResp.contains("AI-UPSTREAM-OK"), "Authorized AI CONNECT must forward to AI upstream (got: \(allowedResp.prefix(120)))")
        expect(aiUp.lastReceivedRequest.contains("Proxy-Authorization: Basic "), "AI upstream request must include Basic Proxy-Authorization header")

        // 2d. Expired TTL -> must reject again!
        authBox.set(AIGuardProxyAuthorization(
            isAllowed: true,
            reason: "expired",
            generation: 1,
            verifiedNode: "US-1",
            expiresAt: Date().addingTimeInterval(-5)
        ))
        let expiredResp = await sendRawTCP(
            port: proxyPort,
            payload: "CONNECT chatgpt.com:443 HTTP/1.1\r\nHost: chatgpt.com:443\r\n\r\n"
        )
        expect(expiredResp.contains("403 Forbidden"), "Expired authorization TTL must immediately reject new AI requests")
    }

    private static func findFreeLoopbackPort() -> Int {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return 27890 }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let ok = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
        guard ok else { return 27890 }
        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                getsockname(fd, sa, &len)
            }
        }
        return Int(UInt16(bigEndian: bound.sin_port))
    }

    private static func sendRawTCP(port: Int, payload: String) async -> String {
        await withCheckedContinuation { cont in
            let conn = NWConnection(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: UInt16(clamping: port))!, using: .tcp)
            let q = DispatchQueue(label: "com.local.netmeter.test.tcpclient")
            final class Once: @unchecked Sendable {
                private let lock = NSLock()
                private var done = false
                func finish(_ val: String, _ cont: CheckedContinuation<String, Never>) {
                    lock.lock()
                    let should = !done
                    done = true
                    lock.unlock()
                    if should { cont.resume(returning: val) }
                }
            }
            let once = Once()
            q.asyncAfter(deadline: .now() + 2.0) {
                conn.cancel()
                once.finish("TIMEOUT", cont)
            }
            conn.stateUpdateHandler = { st in
                if case .ready = st {
                    conn.send(content: Data(payload.utf8), completion: .contentProcessed { _ in
                        conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, _ in
                            let str = data.map { String(decoding: $0, as: UTF8.self) } ?? ""
                            conn.cancel()
                            once.finish(str, cont)
                        }
                    })
                } else if case .failed = st {
                    once.finish("CONNECT_FAILED", cont)
                }
            }
            conn.start(queue: q)
        }
    }
}

private final class MockLoopbackHTTPServer: @unchecked Sendable {
    private(set) var port: Int = 0
    private let listener: NWListener
    private let queue = DispatchQueue(label: "com.local.netmeter.test.mockupstream")
    private let lock = NSLock()
    private var _lastReceivedRequest: String = ""
    var lastReceivedRequest: String {
        lock.withLock { _lastReceivedRequest }
    }

    init(responseBody: String) throws {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
        let l = try NWListener(using: params)
        self.listener = l

        let sem = DispatchSemaphore(value: 0)
        var boundPort = 0
        l.stateUpdateHandler = { st in
            if case .ready = st {
                boundPort = Int(l.port?.rawValue ?? 0)
                sem.signal()
            }
        }
        l.newConnectionHandler = { [weak self] conn in
            conn.start(queue: self?.queue ?? .global())
            conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, _ in
                if let data, let self {
                    let s = String(decoding: data, as: UTF8.self)
                    self.lock.withLock { self._lastReceivedRequest = s }
                }
                let resp = "HTTP/1.1 200 Connection Established\r\nContent-Length: \(responseBody.utf8.count)\r\n\r\n\(responseBody)"
                conn.send(content: Data(resp.utf8), completion: .contentProcessed { _ in
                    conn.cancel()
                })
            }
        }
        l.start(queue: queue)
        _ = sem.wait(timeout: .now() + 2.0)
        self.port = boundPort
    }

    func stop() {
        listener.cancel()
    }
}
