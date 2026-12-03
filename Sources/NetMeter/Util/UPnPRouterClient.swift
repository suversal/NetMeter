import Darwin
import Foundation

/// A11 家庭路由器 WAN 口流量 UPnP IGD 查询客户端（零第三方依赖：原生 POSIX UDP SSDP 发现 + 安全同源 XMLParser SOAP 查询）
struct UPnPRouterResult: Equatable, Sendable {
    let routerName: String
    let controlURL: String
    let totalBytesSent: UInt64
    let totalBytesReceived: UInt64
    let sentBytes: UInt64?
    let receivedBytes: UInt64?
    var mayHave32BitRollover: Bool
    let queriedAt: Date

    init(
        routerName: String,
        controlURL: String,
        totalBytesSent: UInt64,
        totalBytesReceived: UInt64,
        sentBytes: UInt64? = nil,
        receivedBytes: UInt64? = nil,
        mayHave32BitRollover: Bool = false,
        queriedAt: Date
    ) {
        self.routerName = routerName
        self.controlURL = controlURL
        self.totalBytesSent = totalBytesSent
        self.totalBytesReceived = totalBytesReceived
        self.sentBytes = sentBytes
        self.receivedBytes = receivedBytes
        self.mayHave32BitRollover = mayHave32BitRollover
        self.queriedAt = queriedAt
    }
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

private final class UPnPSameOriginRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let origURL = task.originalRequest?.url,
              let nextURL = request.url,
              nextURL.scheme?.lowercased() == "http",
              nextURL.host?.lowercased() == origURL.host?.lowercased(),
              (nextURL.port ?? 80) == (origURL.port ?? 80) else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }
}

private final class IGDDescriptionXMLDelegate: NSObject, XMLParserDelegate {
    let processNamespaces: Bool
    var friendlyName: String?
    var matchedServiceType: String?
    var matchedControlURL: String?

    private var inService = false
    private var curServiceType = ""
    private var curControlURL = ""
    private var currentElement = ""
    private var currentChars = ""

    init(processNamespaces: Bool) {
        self.processNamespaces = processNamespaces
    }

    private func localTag(_ raw: String) -> String {
        if processNamespaces { return raw }
        return raw.split(separator: ":").last.map(String.init) ?? raw
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        let tag = localTag(elementName).lowercased()
        currentElement = tag
        currentChars = ""
        if tag == "service" {
            inService = true
            curServiceType = ""
            curControlURL = ""
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        currentChars += string
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        let tag = localTag(elementName).lowercased()
        let trimmed = currentChars.trimmingCharacters(in: .whitespacesAndNewlines)

        if tag == "friendlyname", !inService, friendlyName == nil, !trimmed.isEmpty {
            friendlyName = trimmed
        } else if inService {
            if tag == "servicetype", !trimmed.isEmpty {
                curServiceType = trimmed
            } else if tag == "controlurl", !trimmed.isEmpty {
                curControlURL = trimmed
            } else if tag == "service" {
                if curServiceType.contains("WANCommonInterfaceConfig"),
                   !curControlURL.isEmpty,
                   matchedControlURL == nil {
                    matchedServiceType = curServiceType
                    matchedControlURL = curControlURL
                }
                inService = false
            }
        }
        currentElement = ""
        currentChars = ""
    }
}

private final class SOAPCounterXMLDelegate: NSObject, XMLParserDelegate {
    let targetTagLower: String
    let processNamespaces: Bool
    var extractedValue: String?
    var hasFault = false

    private var currentChars = ""

    init(targetTag: String, processNamespaces: Bool) {
        self.targetTagLower = targetTag.lowercased()
        self.processNamespaces = processNamespaces
    }

    private func localTag(_ raw: String) -> String {
        if processNamespaces { return raw }
        return raw.split(separator: ":").last.map(String.init) ?? raw
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        let tag = localTag(elementName).lowercased()
        if tag == "fault" {
            hasFault = true
        }
        currentChars = ""
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        currentChars += string
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        let tag = localTag(elementName).lowercased()
        if tag == targetTagLower, extractedValue == nil {
            let trimmed = currentChars.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                extractedValue = trimmed
            }
        }
        currentChars = ""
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
            return .failure(.noIGDFound("未检测到开启 UPnP 的路由器（光猫通常默认关闭此功能），可在右侧手动输入宽带账单总上传量进行核对。"))
        }

        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 2.5
        cfg.timeoutIntervalForResource = 3.0
        let session = URLSession(configuration: cfg, delegate: UPnPSameOriginRedirectDelegate(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        let sem = DispatchSemaphore(value: 0)
        var descData: Data? = nil
        var descStatus: Int = 0

        session.dataTask(with: locationURL) { data, resp, _ in
            descData = data
            descStatus = (resp as? HTTPURLResponse)?.statusCode ?? 0
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + 3.2)

        guard (200...299).contains(descStatus),
              let xmlData = descData,
              let parsed = parseIGDControlURL(xmlData: xmlData, baseURL: locationURL) else {
            return .failure(.soapFailed("已找到路由器（\(locationURL.host ?? "")），但该设备不支持读取外网总流量，建议手动输入账单数据。"))
        }

        let sentOpt = invokeSOAPCounter(
            session: session,
            controlURL: parsed.controlURL,
            serviceType: parsed.serviceType,
            action: "GetTotalBytesSent",
            tag: "NewTotalBytesSent"
        )
        let recvOpt = invokeSOAPCounter(
            session: session,
            controlURL: parsed.controlURL,
            serviceType: parsed.serviceType,
            action: "GetTotalBytesReceived",
            tag: "NewTotalBytesReceived"
        )

        guard let sent = sentOpt else {
            if let onlyRecv = recvOpt {
                return .failure(.soapFailed("路由器（\(parsed.friendlyName)）仅返回累计接收 \(Fmt.bytes(onlyRecv))，未开放外网总上传计数，建议手动输入账单数据核对。"))
            }
            return .failure(.soapFailed("路由器（\(parsed.friendlyName)）未授权读取流量统计，建议手动输入账单数据核对。"))
        }

        guard let recv = recvOpt else {
            return .failure(.soapFailed("路由器（\(parsed.friendlyName)）返回累计发送 \(Fmt.bytes(sent))，但读取累计接收失败，请重试或手动核对账单数据。"))
        }

        let isStandardV1 = parsed.serviceType.contains("WANCommonInterfaceConfig:1")
        let mayRollover = isStandardV1 && (sent < UInt64(UInt32.max) || recv < UInt64(UInt32.max))
        let displayRouterName = mayRollover ? "\(parsed.friendlyName) (32位计数器)" : parsed.friendlyName

        return .success(UPnPRouterResult(
            routerName: displayRouterName,
            controlURL: parsed.controlURL.absoluteString,
            totalBytesSent: sent,
            totalBytesReceived: recv,
            sentBytes: sentOpt,
            receivedBytes: recvOpt,
            mayHave32BitRollover: mayRollover,
            queriedAt: Date()
        ))
    }

    private static func discoverSSDPDescriptionURL(timeoutSeconds: Double) -> URL? {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

        let localSubnets = activePhysicalIPv4Subnets()
        let gatewayIP = LocationDetector.currentGatewayIP()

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

            var senderAddr = sockaddr_in()
            var senderLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = withUnsafeMutablePointer(to: &senderAddr) { sinPtr in
                sinPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                    recvfrom(fd, &buf, buf.count - 1, 0, saPtr, &senderLen)
                }
            }
            guard n > 0, senderAddr.sin_family == sa_family_t(AF_INET) else { continue }

            var ipBuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            var sinAddrCopy = senderAddr.sin_addr
            guard inet_ntop(AF_INET, &sinAddrCopy, &ipBuf, socklen_t(INET_ADDRSTRLEN)) != nil else { continue }
            let responderIP = String(cString: ipBuf)

            let resp = String(decoding: buf.prefix(n), as: UTF8.self)
            for line in resp.split(whereSeparator: \.isNewline) {
                let s = String(line).trimmingCharacters(in: .whitespacesAndNewlines)
                if s.lowercased().hasPrefix("location:") {
                    let rawURL = String(s.dropFirst("location:".count)).trimmingCharacters(in: .whitespacesAndNewlines)
                    if let url = URL(string: rawURL),
                       isSafeRouterDescriptionURL(
                           url,
                           responderIP: responderIP,
                           gatewayIP: gatewayIP,
                           localSubnets: localSubnets
                       ) {
                        return url
                    }
                }
            }
        }
        return nil
    }

    private static func isSafeRouterDescriptionURL(
        _ url: URL,
        responderIP: String,
        gatewayIP: String,
        localSubnets: [(net: UInt32, mask: UInt32)]
    ) -> Bool {
        guard url.scheme?.lowercased() == "http",
              url.user == nil,
              url.password == nil,
              let host = url.host,
              host == responderIP else {
            return false
        }

        var hostInAddr = in_addr()
        guard inet_pton(AF_INET, host, &hostInAddr) == 1 else { return false }
        let hostU32 = UInt32(bigEndian: hostInAddr.s_addr)
        let firstOctet = (hostU32 >> 24) & 0xFF

        // 严格限定为 RFC1918 私网单播 IPv4（排除 127.* 回环、169.254.* 链路本地、0.* 与 >= 224 组播/广播）
        guard LANClassifier.isPrivateV4(host),
              !host.hasPrefix("127."),
              !host.hasPrefix("169.254."),
              !host.hasPrefix("0."),
              firstOctet < 224 else {
            return false
        }

        // 若已知当前默认网关，要求 SSDP 响应源位于网关同一子网
        if !gatewayIP.isEmpty {
            var gwInAddr = in_addr()
            if inet_pton(AF_INET, gatewayIP, &gwInAddr) == 1 {
                let gwU32 = UInt32(bigEndian: gwInAddr.s_addr)
                let mask = localSubnets.first(where: { (gwU32 & $0.mask) == $0.net })?.mask ?? 0xFFFF_FF00
                guard (hostU32 & mask) == (gwU32 & mask) else { return false }
                if mask < 0xFFFF_FFFE && (hostU32 & ~mask) == ~mask { return false }
                return true
            }
        }

        if !localSubnets.isEmpty {
            return localSubnets.contains { sub in
                let inSub = (hostU32 & sub.mask) == sub.net
                let notBcast = sub.mask >= 0xFFFF_FFFE || (hostU32 & ~sub.mask) != ~sub.mask
                return inSub && notBcast
            }
        }
        return true
    }

    private static func activePhysicalIPv4Subnets() -> [(net: UInt32, mask: UInt32)] {
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPtr) == 0, let first = ifaddrPtr else { return [] }
        defer { freeifaddrs(first) }

        var subnets: [(net: UInt32, mask: UInt32)] = []
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = ptr {
            let flags = Int32(cur.pointee.ifa_flags)
            let isUp = (flags & IFF_UP) != 0 && (flags & IFF_LOOPBACK) == 0
            let name = String(cString: cur.pointee.ifa_name)
            if isUp, (name.hasPrefix("en") || name.hasPrefix("bridge")),
               let sa = cur.pointee.ifa_addr, sa.pointee.sa_family == sa_family_t(AF_INET),
               let maskSa = cur.pointee.ifa_netmask, maskSa.pointee.sa_family == sa_family_t(AF_INET) {
                let sin = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                let msin = maskSa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                let ipU32 = UInt32(bigEndian: sin.sin_addr.s_addr)
                let maskU32 = UInt32(bigEndian: msin.sin_addr.s_addr)
                if maskU32 != 0 && (ipU32 >> 16) != 0xA9FE && (ipU32 >> 24) != 127 {
                    subnets.append((ipU32 & maskU32, maskU32))
                }
            }
            ptr = cur.pointee.ifa_next
        }
        return subnets
    }

    static func parseIGDControlURL(xmlData: Data, baseURL: URL) -> (friendlyName: String, controlURL: URL, serviceType: String)? {
        for processNS in [true, false] {
            let parser = XMLParser(data: xmlData)
            parser.shouldProcessNamespaces = processNS
            parser.shouldResolveExternalEntities = false
            let del = IGDDescriptionXMLDelegate(processNamespaces: processNS)
            parser.delegate = del
            _ = parser.parse()

            if let ctrlPath = del.matchedControlURL,
               let fullURL = URL(string: ctrlPath, relativeTo: baseURL)?.absoluteURL {
                // 强制同源 HTTP 校验，阻断跨主机/跨端口 SOAP SSRF
                guard fullURL.scheme?.lowercased() == "http",
                      fullURL.host?.lowercased() == baseURL.host?.lowercased(),
                      (fullURL.port ?? 80) == (baseURL.port ?? 80) else {
                    return nil
                }
                let friendly = del.friendlyName ?? (baseURL.host ?? "家庭路由器")
                let svcType = del.matchedServiceType ?? "urn:schemas-upnp-org:service:WANCommonInterfaceConfig:1"
                return (friendly, fullURL, svcType)
            }
        }
        return nil
    }

    private static func invokeSOAPCounter(
        session: URLSession,
        controlURL: URL,
        serviceType: String,
        action: String,
        tag: String
    ) -> UInt64? {
        let soapService = serviceType.contains("WANCommonInterfaceConfig")
            ? serviceType
            : "urn:schemas-upnp-org:service:WANCommonInterfaceConfig:1"
        let soapBody = """
        <?xml version="1.0"?>
        <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">
          <s:Body>
            <u:\(action) xmlns:u="\(soapService)"></u:\(action)>
          </s:Body>
        </s:Envelope>
        """
        var req = URLRequest(url: controlURL)
        req.httpMethod = "POST"
        req.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
        req.setValue("\"\(soapService)#\(action)\"", forHTTPHeaderField: "SOAPAction")
        req.httpBody = soapBody.data(using: .utf8)

        let sem = DispatchSemaphore(value: 0)
        var respData: Data? = nil
        var statusCode: Int = 0
        session.dataTask(with: req) { data, resp, _ in
            respData = data
            statusCode = (resp as? HTTPURLResponse)?.statusCode ?? 0
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + 2.8)

        guard (200...299).contains(statusCode), let data = respData else {
            return nil
        }
        return parseSOAPCounterXML(data: data, tag: tag)
    }

    static func parseSOAPCounterXML(data: Data, tag: String) -> UInt64? {
        for processNS in [true, false] {
            let parser = XMLParser(data: data)
            parser.shouldProcessNamespaces = processNS
            parser.shouldResolveExternalEntities = false
            let del = SOAPCounterXMLDelegate(targetTag: tag, processNamespaces: processNS)
            parser.delegate = del
            _ = parser.parse()
            if del.hasFault {
                return nil
            }
            if let valStr = del.extractedValue, let val = UInt64(valStr) {
                return val
            }
        }
        return nil
    }
}
