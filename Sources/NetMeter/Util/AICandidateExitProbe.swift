import Foundation

// MARK: - Dedicated Non-AI Candidate Exit Probe (Routes Strictly Through nm-probe -> NM-AI-CANDIDATE)

struct AICandidateProbeObservation: Equatable, Sendable {
    let observedIP: String
    let countryCode: String
    let source: String
    let rttMs: Double?
    let error: String?

    var isValid: Bool {
        error == nil && !observedIP.isEmpty && !countryCode.isEmpty
    }
}

protocol AICandidateExitProbing: Sendable {
    func probeCandidateExit(credentials: GuardListenerCredentials?, fallbackMixedPort: Int) async -> AICandidateProbeObservation
}

extension AICandidateExitProbing {
    func probeCandidateExit(credentials: GuardListenerCredentials?) async -> AICandidateProbeObservation {
        await probeCandidateExit(credentials: credentials, fallbackMixedPort: 0)
    }
}

final class AICandidateExitProbe: AICandidateExitProbing, @unchecked Sendable {
    private let timeoutSeconds: TimeInterval

    init(timeoutSeconds: TimeInterval = 6.0) {
        self.timeoutSeconds = timeoutSeconds
    }

    func probeCandidateExit(credentials: GuardListenerCredentials?, fallbackMixedPort: Int = 0) async -> AICandidateProbeObservation {
        let port: Int
        let user: String
        let pass: String
        if let creds = credentials ?? MihomoConfigTransaction.loadCredentials(), creds.probePort > 0 {
            port = creds.probePort
            user = creds.probeUsername
            pass = creds.probePassword
        } else if fallbackMixedPort > 0 {
            port = fallbackMixedPort
            user = ""
            pass = ""
        } else {
            return AICandidateProbeObservation(
                observedIP: "",
                countryCode: "",
                source: "proxy-probe",
                rttMs: nil,
                error: "未检测到可用的本地代理端口，无法探测出口"
            )
        }

        // Primary: Cloudflare 1.1.1.1 trace (fast, non-AI, returns ip + loc)
        let primary = await probeViaLoopbackHTTPProxy(
            urlString: "https://1.1.1.1/cdn-cgi/trace",
            sourceTag: "1.1.1.1",
            port: port,
            username: user,
            password: pass,
            parser: { Self.parseCloudflareTrace($0) }
        )
        if primary.isValid {
            return primary
        }

        // Secondary fallback: api.ip.sb/geoip (independent non-AI GeoIP source)
        let secondary = await probeViaLoopbackHTTPProxy(
            urlString: "https://api.ip.sb/geoip",
            sourceTag: "api.ip.sb",
            port: port,
            username: user,
            password: pass,
            parser: { Self.parseIPSBGeoIP($0) }
        )
        if secondary.isValid {
            return secondary
        }

        return AICandidateProbeObservation(
            observedIP: "",
            countryCode: "",
            source: "proxy-probe",
            rttMs: nil,
            error: primary.error ?? secondary.error ?? "出口探针均未返回有效结果"
        )
    }

    private func probeViaLoopbackHTTPProxy(
        urlString: String,
        sourceTag: String,
        port: Int,
        username: String,
        password: String,
        parser: @Sendable (Data) -> (ip: String, cc: String)?
    ) async -> AICandidateProbeObservation {
        guard let url = URL(string: urlString) else {
            return AICandidateProbeObservation(observedIP: "", countryCode: "", source: sourceTag, rttMs: nil, error: "无效探针 URL")
        }

        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = timeoutSeconds
        cfg.timeoutIntervalForResource = timeoutSeconds + 1.5
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.httpShouldSetCookies = false
        var proxyDict: [AnyHashable: Any] = [
            kCFNetworkProxiesHTTPEnable as String: 1,
            kCFNetworkProxiesHTTPProxy as String: "127.0.0.1",
            kCFNetworkProxiesHTTPPort as String: port,
            "HTTPSEnable": 1,
            "HTTPSProxy": "127.0.0.1",
            "HTTPSPort": port,
        ]
        if !username.isEmpty {
            proxyDict[kCFProxyUsernameKey as String] = username
            proxyDict[kCFProxyPasswordKey as String] = password
        }
        cfg.connectionProxyDictionary = proxyDict

        let delegate = NoRedirectAuthDelegate(username: username, password: password)
        let session = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue("NetMeter-Guard-Probe/1.0", forHTTPHeaderField: "User-Agent")

        let startNs = DispatchTime.now().uptimeNanoseconds
        do {
            let (data, resp) = try await session.data(for: req)
            let rttMs = Double(DispatchTime.now().uptimeNanoseconds - startNs) / 1_000_000.0
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard status == 200 else {
                return AICandidateProbeObservation(
                    observedIP: "",
                    countryCode: "",
                    source: sourceTag,
                    rttMs: rttMs,
                    error: "\(sourceTag) 返回 HTTP \(status)"
                )
            }
            guard let parsed = parser(data), STUNCodec.isPublicRoutableIP(parsed.ip) else {
                return AICandidateProbeObservation(
                    observedIP: "",
                    countryCode: "",
                    source: sourceTag,
                    rttMs: rttMs,
                    error: "\(sourceTag) 响应缺少公网 IP 或国家码"
                )
            }
            return AICandidateProbeObservation(
                observedIP: parsed.ip,
                countryCode: parsed.cc.uppercased(),
                source: sourceTag,
                rttMs: rttMs,
                error: nil
            )
        } catch {
            return AICandidateProbeObservation(
                observedIP: "",
                countryCode: "",
                source: sourceTag,
                rttMs: nil,
                error: "\(sourceTag) 探测失败：\(error.localizedDescription)"
            )
        }
    }

    // MARK: - Pure Parsers (Unit-Testable)

    nonisolated static func parseCloudflareTrace(_ data: Data) -> (ip: String, cc: String)? {
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        var ip = ""
        var loc = ""
        for line in text.split(whereSeparator: \.isNewline) {
            if line.hasPrefix("ip=") {
                ip = String(line.dropFirst(3)).trimmingCharacters(in: .whitespacesAndNewlines)
            } else if line.hasPrefix("loc=") {
                loc = String(line.dropFirst(4)).trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            }
        }
        guard !ip.isEmpty, !loc.isEmpty else { return nil }
        return (ip, loc)
    }

    nonisolated static func parseIPSBGeoIP(_ data: Data) -> (ip: String, cc: String)? {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let ip = json["ip"] as? String,
              let cc = json["country_code"] as? String,
              !ip.isEmpty, !cc.isEmpty else {
            return nil
        }
        return (ip.trimmingCharacters(in: .whitespacesAndNewlines), cc.trimmingCharacters(in: .whitespacesAndNewlines).uppercased())
    }
}

private final class NoRedirectAuthDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    let username: String
    let password: String

    init(username: String, password: String) {
        self.username = username
        self.password = password
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        // Strictly forbid redirects so probe cannot be bounced to unintended hosts
        completionHandler(nil)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        if challenge.protectionSpace.isProxy() {
            let cred = URLCredential(user: username, password: password, persistence: .forSession)
            completionHandler(.useCredential, cred)
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }
}
