import Foundation
import Network

// MARK: - Phase 2: Local Loopback Fail-Closed Guard Proxy (HTTP CONNECT + Plain HTTP, Zero TLS MITM)

struct AIGuardLoopbackProxyConfig: Equatable, Sendable {
    var listenPort: Int = AIGuardRuleCatalog.defaultGuardProxyPort
    var aiUpstreamPort: Int = AIGuardRuleCatalog.defaultAIListenerPort
    var aiUpstreamUsername: String = ""
    var aiUpstreamPassword: String = ""
    var normalUpstreamPort: Int = 7897
    var customProtectedHosts: [String] = []
    var strictBlockRawIPs: Bool = true
}

struct AIGuardLoopbackProxyStats: Equatable, Sendable {
    var isListening: Bool = false
    var listenPort: Int = AIGuardRuleCatalog.defaultGuardProxyPort
    var activeAITunnelCount: Int = 0
    var blockedRequestCount: Int = 0
    var allowedAIRequestCount: Int = 0
    var lastError: String? = nil
}

final class AIGuardLoopbackProxy: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.local.netmeter.aiguard.loopbackproxy", qos: .userInitiated)
    private let lock = NSLock()

    private let authBox: AIGuardAuthorizationBox
    private var config: AIGuardLoopbackProxyConfig
    private var listener: NWListener? = nil
    private var activeAITunnels: [UUID: TunnelPair] = [:]
    private var stats = AIGuardLoopbackProxyStats()
    private var onStatsChanged: (@Sendable (AIGuardLoopbackProxyStats) -> Void)?

    private final class TunnelPair: @unchecked Sendable {
        let id = UUID()
        let client: NWConnection
        let upstream: NWConnection
        var isClosed = false

        init(client: NWConnection, upstream: NWConnection) {
            self.client = client
            self.upstream = upstream
        }

        func cancel() {
            guard !isClosed else { return }
            isClosed = true
            client.cancel()
            upstream.cancel()
        }
    }

    init(
        authBox: AIGuardAuthorizationBox,
        config: AIGuardLoopbackProxyConfig = AIGuardLoopbackProxyConfig()
    ) {
        self.authBox = authBox
        self.config = config
    }

    func setStatsCallback(_ cb: @escaping @Sendable (AIGuardLoopbackProxyStats) -> Void) {
        lock.lock()
        onStatsChanged = cb
        let snap = stats
        lock.unlock()
        cb(snap)
    }

    func currentStats() -> AIGuardLoopbackProxyStats {
        lock.lock()
        defer { lock.unlock() }
        return stats
    }

    func updateConfig(_ newConfig: AIGuardLoopbackProxyConfig) {
        lock.lock()
        let needRestart = (listener != nil && newConfig.listenPort != config.listenPort)
        config = newConfig
        lock.unlock()
        if needRestart {
            stop()
            _ = start()
        }
    }

    @discardableResult
    func start() -> Bool {
        lock.lock()
        if listener != nil {
            lock.unlock()
            return true
        }
        let portNum = config.listenPort
        lock.unlock()

        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(clamping: portNum)) else {
            updateStats { s in
                s.isListening = false
                s.lastError = "无效监听端口：\(portNum)"
            }
            return false
        }

        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: nwPort)
        params.allowLocalEndpointReuse = true

        do {
            let newListener = try NWListener(using: params)
            newListener.stateUpdateHandler = { [weak self] st in
                guard let self else { return }
                switch st {
                case .ready:
                    let actualPort = Int(newListener.port?.rawValue ?? UInt16(clamping: portNum))
                    self.updateStats { s in
                        s.isListening = true
                        s.listenPort = actualPort
                        s.lastError = nil
                    }
                case .failed(let err):
                    self.updateStats { s in
                        s.isListening = false
                        s.lastError = "代理监听失败：\(err.localizedDescription)"
                    }
                case .cancelled:
                    self.updateStats { s in
                        s.isListening = false
                    }
                default:
                    break
                }
            }

            newListener.newConnectionHandler = { [weak self] conn in
                self?.handleIncomingClient(conn)
            }

            lock.lock()
            listener = newListener
            lock.unlock()

            newListener.start(queue: queue)
            return true
        } catch {
            updateStats { s in
                s.isListening = false
                s.lastError = "启动本地保护代理失败：\(error.localizedDescription)"
            }
            return false
        }
    }

    func stop() {
        killAllActiveAITunnels()
        lock.lock()
        let old = listener
        listener = nil
        lock.unlock()
        old?.cancel()
        updateStats { s in
            s.isListening = false
            s.activeAITunnelCount = 0
        }
    }

    /// Immediately terminate all open AI tunnels (WebSocket / SSE / HTTP/2) when state trips!
    func killAllActiveAITunnels() {
        lock.lock()
        let pairs = Array(activeAITunnels.values)
        activeAITunnels.removeAll()
        stats.activeAITunnelCount = 0
        let cb = onStatsChanged
        let snap = stats
        lock.unlock()

        for p in pairs {
            p.cancel()
        }
        cb?(snap)
    }

    // MARK: - Connection Handling

    private func handleIncomingClient(_ client: NWConnection) {
        client.start(queue: queue)
        readHTTPHeader(from: client, accumulated: Data()) { [weak self] headerData, remainder in
            guard let self else {
                client.cancel()
                return
            }
            guard let headerData,
                  let parsed = Self.parseInitialHTTPRequest(headerData) else {
                Self.sendSimpleHTTPResponse(client, status: "400 Bad Request", body: "Invalid proxy request")
                return
            }

            self.lock.lock()
            let cfg = self.config
            self.lock.unlock()

            // 1. Prevent proxy self-recursion
            let normHost = AIGuardRuleCatalog.normalizeHost(parsed.targetHost)
            if (normHost == "127.0.0.1" || normHost == "localhost" || normHost == "::1")
                && (parsed.targetPort == cfg.listenPort || parsed.targetPort == cfg.aiUpstreamPort) {
                Self.sendSimpleHTTPResponse(client, status: "403 Forbidden", body: "Proxy loop rejected")
                return
            }

            // 2. Classify whether target requires fail-closed AI gate authorization
            let isAI = Self.shouldEnforceAIGate(
                host: normHost,
                customHosts: cfg.customProtectedHosts,
                strictBlockRawIPs: cfg.strictBlockRawIPs
            )

            if isAI {
                let auth = self.authBox.get()
                guard auth.isCurrentlyValid() else {
                    self.updateStats { s in s.blockedRequestCount += 1 }
                    Self.sendSimpleHTTPResponse(
                        client,
                        status: "403 Forbidden",
                        extraHeaders: ["X-NetMeter-AI-Guard: blocked"],
                        body: "NetMeter AI Guard blocked connection to \(normHost): \(auth.reason)"
                    )
                    return
                }
                self.updateStats { s in s.allowedAIRequestCount += 1 }
                self.forwardToUpstream(
                    client: client,
                    parsed: parsed,
                    rawHeader: headerData,
                    remainder: remainder,
                    upstreamPort: cfg.aiUpstreamPort,
                    upstreamUser: cfg.aiUpstreamUsername,
                    upstreamPass: cfg.aiUpstreamPassword,
                    trackAsAITunnel: true
                )
            } else {
                // Non-AI traffic (npm, github, etc.) -> route to Mihomo mixed-port (never direct fallback!)
                guard cfg.normalUpstreamPort > 0 else {
                    Self.sendSimpleHTTPResponse(client, status: "502 Bad Gateway", body: "No upstream proxy port configured")
                    return
                }
                self.forwardToUpstream(
                    client: client,
                    parsed: parsed,
                    rawHeader: headerData,
                    remainder: remainder,
                    upstreamPort: cfg.normalUpstreamPort,
                    upstreamUser: "",
                    upstreamPass: "",
                    trackAsAITunnel: false
                )
            }
        }
    }

    private func forwardToUpstream(
        client: NWConnection,
        parsed: ParsedProxyRequest,
        rawHeader: Data,
        remainder: Data,
        upstreamPort: Int,
        upstreamUser: String,
        upstreamPass: String,
        trackAsAITunnel: Bool
    ) {
        guard let port = NWEndpoint.Port(rawValue: UInt16(clamping: upstreamPort)) else {
            Self.sendSimpleHTTPResponse(client, status: "502 Bad Gateway", body: "Invalid upstream port")
            return
        }

        let upstream = NWConnection(host: .ipv4(.loopback), port: port, using: .tcp)
        let pair = TunnelPair(client: client, upstream: upstream)

        if trackAsAITunnel {
            lock.lock()
            activeAITunnels[pair.id] = pair
            stats.activeAITunnelCount = activeAITunnels.count
            let cb = onStatsChanged
            let snap = stats
            lock.unlock()
            cb?(snap)
        }

        let cleanup: @Sendable () -> Void = { [weak self] in
            pair.cancel()
            guard trackAsAITunnel, let self else { return }
            self.lock.lock()
            let removed = self.activeAITunnels.removeValue(forKey: pair.id) != nil
            if removed {
                self.stats.activeAITunnelCount = self.activeAITunnels.count
            }
            let cb = self.onStatsChanged
            let snap = self.stats
            self.lock.unlock()
            if removed { cb?(snap) }
        }

        var didStartForwarding = false
        upstream.stateUpdateHandler = { [weak self] st in
            guard let self else { return }
            switch st {
            case .ready:
                guard !didStartForwarding else { return }
                didStartForwarding = true
                // Inject Proxy-Authorization header if upstream listener requires Basic auth
                let outgoingHeader = Self.injectProxyAuthIfNeeded(
                    rawHeader: rawHeader,
                    username: upstreamUser,
                    password: upstreamPass
                )
                var initialPayload = outgoingHeader
                if !remainder.isEmpty {
                    initialPayload.append(remainder)
                }
                upstream.send(content: initialPayload, completion: .contentProcessed { err in
                    if err != nil {
                        cleanup()
                        return
                    }
                    self.pump(from: client, to: upstream, onDone: cleanup)
                    self.pump(from: upstream, to: client, onDone: cleanup)
                })
            case .failed, .cancelled:
                if !didStartForwarding {
                    Self.sendSimpleHTTPResponse(client, status: "502 Bad Gateway", body: "Upstream Mihomo proxy unavailable")
                }
                cleanup()
            default:
                break
            }
        }
        upstream.start(queue: queue)
    }

    private func pump(from src: NWConnection, to dst: NWConnection, onDone: @escaping @Sendable () -> Void) {
        src.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, err in
            if let data, !data.isEmpty {
                dst.send(content: data, completion: .contentProcessed { sendErr in
                    if sendErr != nil || isComplete || err != nil {
                        onDone()
                    } else {
                        self?.pump(from: src, to: dst, onDone: onDone)
                    }
                })
            } else {
                onDone()
            }
        }
    }

    private func readHTTPHeader(
        from conn: NWConnection,
        accumulated: Data,
        completion: @escaping @Sendable (Data?, Data) -> Void
    ) {
        let delimiter = Data([0x0D, 0x0A, 0x0D, 0x0A]) // \r\n\r\n
        if let range = accumulated.range(of: delimiter) {
            let header = accumulated.subdata(in: 0..<range.upperBound)
            let rest = accumulated.subdata(in: range.upperBound..<accumulated.count)
            completion(header, rest)
            return
        }
        if accumulated.count > 32768 {
            completion(nil, Data())
            return
        }
        conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, isComplete, err in
            guard let self else {
                completion(nil, Data())
                return
            }
            var next = accumulated
            if let data { next.append(data) }
            if let range = next.range(of: delimiter) {
                let header = next.subdata(in: 0..<range.upperBound)
                let rest = next.subdata(in: range.upperBound..<next.count)
                completion(header, rest)
                return
            }
            if isComplete || err != nil || data == nil {
                completion(nil, Data())
                return
            }
            self.readHTTPHeader(from: conn, accumulated: next, completion: completion)
        }
    }

    private func updateStats(_ mutate: (inout AIGuardLoopbackProxyStats) -> Void) {
        lock.lock()
        mutate(&stats)
        let snap = stats
        let cb = onStatsChanged
        lock.unlock()
        cb?(snap)
    }

    // MARK: - Pure Request Parsing & Classification Helpers (Unit-Testable)

    struct ParsedProxyRequest: Equatable, Sendable {
        let method: String
        let targetHost: String
        let targetPort: Int
        let isConnect: Bool
    }

    nonisolated static func shouldEnforceAIGate(
        host: String,
        customHosts: [String],
        strictBlockRawIPs: Bool
    ) -> Bool {
        if AIGuardRuleCatalog.isProtectedAIHost(host, customHosts: customHosts) {
            return true
        }
        if AIGuardRuleCatalog.isSharedAuthTelemetryHost(host) {
            return true
        }
        if strictBlockRawIPs && AIGuardRuleCatalog.isIPAddressLiteral(host) {
            // Allow loopback/LAN IPs, but gate public IP literals in strict CLI mode
            let isV6 = host.contains(":")
            if !LANClassifier.isLANAddress(host, isV6: isV6) {
                return true
            }
        }
        return false
    }

    nonisolated static func parseInitialHTTPRequest(_ headerData: Data) -> ParsedProxyRequest? {
        guard let text = String(data: headerData, encoding: .utf8) else { return nil }
        let lines = text.components(separatedBy: "\r\n")
        guard let requestLine = lines.first, !requestLine.isEmpty else { return nil }
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 2 else { return nil }
        let method = String(parts[0]).uppercased()
        let target = String(parts[1])

        if method == "CONNECT" {
            let (host, port) = splitAuthority(target, defaultPort: 443)
            guard !host.isEmpty else { return nil }
            return ParsedProxyRequest(method: method, targetHost: host, targetPort: port, isConnect: true)
        }

        // Plain HTTP proxy request (e.g. GET http://api.openai.com/v1/models HTTP/1.1)
        if let url = URL(string: target), let host = url.host, !host.isEmpty {
            let defaultPort = (url.scheme?.lowercased() == "https") ? 443 : 80
            return ParsedProxyRequest(method: method, targetHost: host, targetPort: url.port ?? defaultPort, isConnect: false)
        }

        // Fallback to Host: header
        for line in lines.dropFirst() {
            if line.lowercased().hasPrefix("host:") {
                let val = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
                let (host, port) = splitAuthority(val, defaultPort: 80)
                if !host.isEmpty {
                    return ParsedProxyRequest(method: method, targetHost: host, targetPort: port, isConnect: false)
                }
            }
        }
        return nil
    }

    nonisolated static func splitAuthority(_ authority: String, defaultPort: Int) -> (host: String, port: Int) {
        let s = authority.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("["), let close = s.firstIndex(of: "]") {
            let host = String(s[s.index(after: s.startIndex)..<close])
            let after = s[s.index(after: close)...]
            if after.hasPrefix(":"), let p = Int(after.dropFirst()) {
                return (host, p)
            }
            return (host, defaultPort)
        }
        if let colon = s.lastIndex(of: ":"), s.firstIndex(of: ":") == colon,
           let p = Int(s[s.index(after: colon)...]) {
            return (String(s[..<colon]), p)
        }
        return (s, defaultPort)
    }

    private nonisolated static func injectProxyAuthIfNeeded(
        rawHeader: Data,
        username: String,
        password: String
    ) -> Data {
        guard !username.isEmpty else { return rawHeader }
        guard let text = String(data: rawHeader, encoding: .utf8),
              let firstCRLF = text.range(of: "\r\n") else {
            return rawHeader
        }
        let token = Data("\(username):\(password)".utf8).base64EncodedString()
        let authHeader = "Proxy-Authorization: Basic \(token)\r\n"
        var out = String(text[..<firstCRLF.upperBound])
        out += authHeader
        out += String(text[firstCRLF.upperBound...])
        return Data(out.utf8)
    }

    private nonisolated static func sendSimpleHTTPResponse(
        _ conn: NWConnection,
        status: String,
        extraHeaders: [String] = [],
        body: String
    ) {
        let bodyData = Data(body.utf8)
        var lines = [
            "HTTP/1.1 \(status)",
            "Content-Type: text/plain; charset=utf-8",
            "Content-Length: \(bodyData.count)",
            "Connection: close",
        ]
        lines.append(contentsOf: extraHeaders)
        var payload = Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
        payload.append(bodyData)
        conn.send(content: payload, completion: .contentProcessed { _ in
            conn.cancel()
        })
    }
}
