import Foundation

/// A12 局域网同网设备只读发现器（基于系统 ARP 表 + Bonjour 服务解析，仅展示同网设备列表，绝不抓包）
struct LANDeviceItem: Identifiable, Equatable, Sendable {
    var id: String { "\(ipAddress)|\(macAddress)" }
    let ipAddress: String
    let macAddress: String
    let interfaceName: String
    var displayName: String
    let isGatewayOrSelfHint: String
}

final class BonjourNameCollector: NSObject, NetServiceBrowserDelegate, NetServiceDelegate {
    private var browsers: [NetServiceBrowser] = []
    private var services: [NetService] = []
    var ipToName: [String: String] = [:]

    func startBrowse() {
        let types = ["_smb._tcp.", "_airplay._tcp.", "_raop._tcp.", "_companion-link._tcp.", "_http._tcp."]
        for t in types {
            let b = NetServiceBrowser()
            b.delegate = self
            b.searchForServices(ofType: t, inDomain: "local.")
            browsers.append(b)
        }
    }

    func stopAll() {
        browsers.forEach { $0.stop() }
        services.forEach { $0.stop() }
        browsers.removeAll()
        services.removeAll()
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        service.delegate = self
        services.append(service)
        service.resolve(withTimeout: 1.2)
    }

    func netServiceDidResolveAddress(_ sender: NetService) {
        guard let addrs = sender.addresses else { return }
        for data in addrs {
            data.withUnsafeBytes { rawBuf in
                guard let base = rawBuf.baseAddress else { return }
                let sa = base.assumingMemoryBound(to: sockaddr.self)
                if sa.pointee.sa_family == sa_family_t(AF_INET) {
                    let sin = base.assumingMemoryBound(to: sockaddr_in.self)
                    var addr = sin.pointee.sin_addr
                    var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                    if inet_ntop(AF_INET, &addr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil {
                        let ip = String(cString: buf)
                        if !sender.name.isEmpty {
                            ipToName[ip] = sender.name
                        }
                    }
                }
            }
        }
    }
}

enum LANScanner {
    static func scanAsync(
        localIP: String,
        completion: @escaping @MainActor @Sendable ([LANDeviceItem]) -> Void
    ) {
        DispatchQueue.main.async {
            let collector = BonjourNameCollector()
            collector.startBrowse()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                let bonjourNames = collector.ipToName
                collector.stopAll()
                DispatchQueue.global(qos: .userInitiated).async {
                    let devices = parseARPTable(localIP: localIP, bonjourMap: bonjourNames)
                    DispatchQueue.main.async {
                        completion(devices)
                    }
                }
            }
        }
    }

    private static func parseARPTable(localIP: String, bonjourMap: [String: String]) -> [LANDeviceItem] {
        guard let out = SafeProcessRunner.run(executable: "/usr/sbin/arp", arguments: ["-a"], timeout: 3.0),
              !out.timedOut,
              let text = String(data: out.stdout, encoding: .utf8) else {
            return []
        }

        var items: [LANDeviceItem] = []
        var seenIPs = Set<String>()

        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = String(rawLine)
            if line.contains("incomplete") { continue }
            // 格式示例: router.local (192.168.1.1) at aa:bb:cc:dd:ee:ff on en0 ifscope [ethernet]
            guard let openParen = line.firstIndex(of: "("),
                  let closeParen = line[openParen...].firstIndex(of: ")") else { continue }

            let hostPart = String(line[..<openParen]).trimmingCharacters(in: .whitespaces)
            let ip = String(line[line.index(after: openParen)..<closeParen])
            if ip.hasPrefix("224.") || ip.hasPrefix("239.") || ip.hasSuffix(".255") || seenIPs.contains(ip) {
                continue
            }

            let afterClose = String(line[line.index(after: closeParen)...])
            let tokens = afterClose.split(whereSeparator: \.isWhitespace).map(String.init)
            guard let atIdx = tokens.firstIndex(of: "at"), atIdx + 1 < tokens.count else { continue }
            let mac = tokens[atIdx + 1].lowercased()
            if mac == "ff:ff:ff:ff:ff:ff" || !mac.contains(":") { continue }

            var iface = "en0"
            if let onIdx = tokens.firstIndex(of: "on"), onIdx + 1 < tokens.count {
                iface = tokens[onIdx + 1]
            }
            guard iface.hasPrefix("en") || iface.hasPrefix("bridge") else { continue }

            seenIPs.insert(ip)

            let friendly: String
            if let bName = bonjourMap[ip], !bName.isEmpty {
                friendly = bName
            } else if hostPart != "?" && !hostPart.isEmpty {
                friendly = hostPart
            } else if ip.hasSuffix(".1") {
                friendly = "局域网网关 / 路由器"
            } else {
                friendly = vendorHint(forMAC: mac) ?? "同网终端设备"
            }

            let hint: String
            if ip == localIP {
                hint = "本机"
            } else if ip.hasSuffix(".1") {
                hint = "网关"
            } else {
                hint = ""
            }

            items.append(LANDeviceItem(
                ipAddress: ip,
                macAddress: mac,
                interfaceName: iface,
                displayName: friendly,
                isGatewayOrSelfHint: hint
            ))
        }

        return items.sorted { a, b in
            if a.isGatewayOrSelfHint != b.isGatewayOrSelfHint {
                return !a.isGatewayOrSelfHint.isEmpty
            }
            return a.ipAddress.localizedStandardCompare(b.ipAddress) == .orderedAscending
        }
    }

    private static func vendorHint(forMAC mac: String) -> String? {
        let prefix = mac.split(separator: ":").prefix(3).map { $0.count == 1 ? "0\($0)" : String($0) }.joined(separator: ":")
        switch prefix {
        case "00:11:32", "90:09:d0": return "群晖 Synology NAS"
        case "24:5e:be", "00:08:9b": return "威联通 QNAP NAS"
        case "ec:41:18", "28:d1:27", "8c:53:c3": return "小米 / 米家设备"
        default: return nil
        }
    }
}
