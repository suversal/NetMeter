import Darwin
import Foundation

/// A11 家庭路由器 WAN 口流量 UPnP IGD 查询客户端（零第三方依赖：原生 POSIX UDP SSDP 发现 + SOAP GetTotalBytesSent）
struct UPnPRouterResult: Equatable, Sendable {
    let routerName: String
    let controlURL: String
    let totalBytesSent: UInt64
    let totalBytesReceived: UInt64
    let queriedAt: Date
}

enum UPnPRouterError: Error, Sendable {
    case noIGDFound(String)
    case soapFailed(String)

    var message: String {
        switch self {
        case .noIGDFound(let s), .soapFailed(let s): return s
        }
    }
}

enum UPnPRouterClient {
    static func queryRouterWANStatsAsync(
        completion: @escaping @MainActor @Sendable (Result<UPnPRouterResult, UPnPRouterError>) -> Void
    ) {
        DispatchQueue.global(qos: .userInitiated).async {
            let result = performBlockingQuery()
            DispatchQueue.main.async {
                completion(result)
            }
        }
    }

    private static func performBlockingQuery() -> Result<UPnPRouterResult, UPnPRouterError> {
        guard let locationURL = discoverSSDPDescriptionURL(timeoutSeconds: 2.0) else {
            return .failure(.noIGDFound("未在局域网发现开启 UPnP IGD 的家庭路由器（多数运营商光猫默认关闭 UPnP），可在下方手动输入宽带账单总上行进行占比核对。"))
        }

        let sem = DispatchSemaphore(value: 0)
        var descData: Data? = nil
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 2.5
        cfg.timeoutIntervalForResource = 3.0
        let session = URLSession(configuration: cfg)

        session.dataTask(with: locationURL) { data, _, _ in
            descData = data
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + 3.2)

        guard let xmlData = descData,
              let parsed = parseIGDControlURL(xmlData: xmlData, baseURL: locationURL) else {
            return .failure(.soapFailed("已发现网关设备（\(locationURL.host ?? "")），但该设备未暴露 WANCommonInterfaceConfig 流量统计接口。"))
        }

        guard let sent = invokeSOAPCounter(session: session, controlURL: parsed.controlURL, action: "GetTotalBytesSent", tag: "NewTotalBytesSent") else {
            return .failure(.soapFailed("路由器（\(parsed.friendlyName)）拒绝了 UPnP WAN 字节计数查询，建议使用手动账单对比。"))
        }
        let recv = invokeSOAPCounter(session: session, controlURL: parsed.controlURL, action: "GetTotalBytesReceived", tag: "NewTotalBytesReceived") ?? 0

        return .success(UPnPRouterResult(
            routerName: parsed.friendlyName,
            controlURL: parsed.controlURL.absoluteString,
            totalBytesSent: sent,
            totalBytesReceived: recv,
            queriedAt: Date()
        ))
    }

    private static func discoverSSDPDescriptionURL(timeoutSeconds: Double) -> URL? {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(1900).bigEndian
        inet_pton(AF_INET, "239.255.255.250", &addr.sin_addr)

        let targets = [
            "urn:schemas-upnp-org:service:WANCommonInterfaceConfig:1",
            "urn:schemas-upnp-org:device:InternetGatewayDevice:1",
        ]
        for st in targets {
            let payload = "M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\nMAN: \"ssdp:discover\"\r\nMX: 1\r\nST: \(st)\r\n\r\n"
            payload.withCString { ptr in
                withUnsafePointer(to: &addr) { saPtr in
                    saPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                        _ = sendto(fd, ptr, strlen(ptr), 0, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
        }

        let deadline = Date().addingTimeInterval(timeoutSeconds)
        var buf = [UInt8](repeating: 0, count: 4096)

        while Date() < deadline {
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let waitMs = Int32(max(50, min(500, deadline.timeIntervalSinceNow * 1000)))
            let ready = poll(&pfd, 1, waitMs)
            if ready <= 0 { continue }

            let n = recv(fd, &buf, buf.count - 1, 0)
            guard n > 0 else { continue }
            let resp = String(decoding: buf.prefix(n), as: UTF8.self)
            for line in resp.split(whereSeparator: \.isNewline) {
                let s = String(line).trimmingCharacters(in: .whitespacesAndNewlines)
                if s.lowercased().hasPrefix("location:") {
                    let rawURL = String(s.dropFirst("location:".count)).trimmingCharacters(in: .whitespacesAndNewlines)
                    if let url = URL(string: rawURL) {
                        return url
                    }
                }
            }
        }
        return nil
    }

    private static func parseIGDControlURL(xmlData: Data, baseURL: URL) -> (friendlyName: String, controlURL: URL)? {
        guard let xml = String(data: xmlData, encoding: .utf8) else { return nil }
        let friendly = extractXMLTag("friendlyName", in: xml) ?? (baseURL.host ?? "家庭路由器")

        // 定位包含 WANCommonInterfaceConfig 的 service 块
        let blocks = xml.components(separatedBy: "<service>")
        for block in blocks.dropFirst() {
            if block.contains("WANCommonInterfaceConfig"),
               let ctrlPath = extractXMLTag("controlURL", in: block),
               let fullURL = URL(string: ctrlPath, relativeTo: baseURL)?.absoluteURL {
                return (friendly, fullURL)
            }
        }
        return nil
    }

    private static func invokeSOAPCounter(session: URLSession, controlURL: URL, action: String, tag: String) -> UInt64? {
        let soapBody = """
        <?xml version="1.0"?>
        <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">
          <s:Body>
            <u:\(action) xmlns:u="urn:schemas-upnp-org:service:WANCommonInterfaceConfig:1"></u:\(action)>
          </s:Body>
        </s:Envelope>
        """
        var req = URLRequest(url: controlURL)
        req.httpMethod = "POST"
        req.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
        req.setValue("\"urn:schemas-upnp-org:service:WANCommonInterfaceConfig:1#\(action)\"", forHTTPHeaderField: "SOAPAction")
        req.httpBody = soapBody.data(using: .utf8)

        let sem = DispatchSemaphore(value: 0)
        var respData: Data? = nil
        session.dataTask(with: req) { data, _, _ in
            respData = data
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + 2.8)

        guard let data = respData,
              let xml = String(data: data, encoding: .utf8),
              let valStr = extractXMLTag(tag, in: xml)?.trimmingCharacters(in: .whitespacesAndNewlines),
              let val = UInt64(valStr) else {
            return nil
        }
        return val
    }

    private static func extractXMLTag(_ tag: String, in text: String) -> String? {
        guard let openRange = text.range(of: "<\(tag)>", options: .caseInsensitive),
              let closeRange = text.range(of: "</\(tag)>", options: .caseInsensitive, range: openRange.upperBound..<text.endIndex) else {
            return nil
        }
        return String(text[openRange.upperBound..<closeRange.lowerBound])
    }
}
