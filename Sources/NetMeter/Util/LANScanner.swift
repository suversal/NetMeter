import Darwin
import Foundation

/// A12 局域网同网设备只读发现器（基于轻量 ARP 预热 + 系统 ARP 表 + Bonjour IPv4/IPv6 mDNS 服务解析，绝不抓包）
struct LANDeviceItem: Identifiable, Equatable, Sendable {
    var id: String { "\(ipAddress)|\(macAddress)" }
    let ipAddress: String
    let macAddress: String
    let interfaceName: String
    var displayName: String
    let isGatewayOrSelfHint: String
}

struct BonjourResolvedHost: Sendable {
    let name: String
    let hostName: String
    let ipv4: String
    let ipv6: String
}

final class BonjourNameCollector: NSObject, NetServiceBrowserDelegate, NetServiceDelegate {
    private var browsers: [NetServiceBrowser] = []
    private var services: [NetService] = []
    var ipToName: [String: String] = [:]
    var resolvedHosts: [BonjourResolvedHost] = []

    func startBrowse() {
        let types = [
            "_smb._tcp.",
            "_airplay._tcp.",
            "_raop._tcp.",
            "_companion-link._tcp.",
            "_http._tcp.",
            "_ssh._tcp.",
            "_ipp._tcp.",
            "_hap._tcp."
        ]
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
        let serviceName = sender.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !serviceName.isEmpty else { return }
        let cleanHost = (sender.hostName ?? "").trimmingCharacters(in: CharacterSet(charactersIn: ". \t\r\n"))

        var firstV4 = ""
        var firstV6 = ""
        for data in addrs {
            data.withUnsafeBytes { rawBuf in
                guard let base = rawBuf.baseAddress else { return }
                let sa = base.assumingMemoryBound(to: sockaddr.self)
                if sa.pointee.sa_family == sa_family_t(AF_INET), data.count >= MemoryLayout<sockaddr_in>.size {
                    let sin = base.assumingMemoryBound(to: sockaddr_in.self)
                    var addr = sin.pointee.sin_addr
                    var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                    if inet_ntop(AF_INET, &addr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil {
                        let ip = String(cString: buf)
                        if !ip.hasPrefix("127.") {
                            ipToName[ip] = serviceName
                            if firstV4.isEmpty { firstV4 = ip }
                        }
                    }
                } else if sa.pointee.sa_family == sa_family_t(AF_INET6), data.count >= MemoryLayout<sockaddr_in6>.size {
                    let sin6 = base.assumingMemoryBound(to: sockaddr_in6.self)
                    var addr6 = sin6.pointee.sin6_addr
                    var buf6 = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
                    if inet_ntop(AF_INET6, &addr6, &buf6, socklen_t(INET6_ADDRSTRLEN)) != nil {
                        let ip6 = String(cString: buf6)
                        if ip6 != "::1" && !ip6.isEmpty {
                            ipToName[ip6] = serviceName
                            if firstV6.isEmpty || (firstV6.lowercased().hasPrefix("fe80:") && !ip6.lowercased().hasPrefix("fe80:")) {
                                firstV6 = ip6
                            }
                        }
                    }
                }
            }
        }

        if !firstV4.isEmpty || !firstV6.isEmpty || !cleanHost.isEmpty {
            resolvedHosts.append(BonjourResolvedHost(
                name: serviceName,
                hostName: cleanHost,
                ipv4: firstV4,
                ipv6: firstV6
            ))
        }
    }
}

enum LANScanner {
    static func scanAsync(
        localIP: String,
        gatewayIP: String = "",
        completion: @escaping @MainActor @Sendable ([LANDeviceItem]) -> Void
    ) {
        // 后台并发执行轻量非阻塞 /24 UDP ARP 预热（仅 1 个非阻塞 socket，耗时 < 3ms，唤醒静默设备进入系统 ARP 缓存）
        DispatchQueue.global(qos: .utility).async {
            warmUpSubnetARPNonBlocking(localIP: localIP)
        }

        DispatchQueue.main.async {
            let collector = BonjourNameCollector()
            collector.startBrowse()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                let bonjourNames = collector.ipToName
                let bonjourHosts = collector.resolvedHosts
                collector.stopAll()
                DispatchQueue.global(qos: .userInitiated).async {
                    let effectiveGateway = gatewayIP.isEmpty
                        ? LocationDetector.currentGatewayIP(localIP: localIP)
                        : gatewayIP
                    let devices = parseARPTable(
                        localIP: localIP,
                        gatewayIP: effectiveGateway,
                        bonjourMap: bonjourNames,
                        bonjourHosts: bonjourHosts
                    )
                    DispatchQueue.main.async {
                        completion(devices)
                    }
                }
            }
        }
    }

    /// 根据 localIP 精确匹配本机物理/桥接接口的真实 IPv4 子网掩码与接口索引，严禁越过真实子网边界（如 /26）或泄露到非直连路由
    static func resolveOnLinkTargetsForIPv4(_ localIP: String, maxHosts: Int = 510) -> (ifIndex: UInt32, targets: [UInt32])? {
        guard LANClassifier.isPrivateV4(localIP) else { return nil }
        var localIn = in_addr()
        guard inet_pton(AF_INET, localIP, &localIn) == 1 else { return nil }
        let localU32 = UInt32(bigEndian: localIn.s_addr)

        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPtr) == 0, let first = ifaddrPtr else { return nil }
        defer { freeifaddrs(first) }

        var matchedMaskU32: UInt32 = 0
        var matchedIfIndex: UInt32 = 0
        var cur: UnsafeMutablePointer<ifaddrs>? = first
        while let p = cur {
            let ifa = p.pointee
            let name = String(cString: ifa.ifa_name)
            if (name.hasPrefix("en") || name.hasPrefix("bridge")),
               (Int32(ifa.ifa_flags) & IFF_UP) != 0,
               let addr = ifa.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET),
               let mask = ifa.ifa_netmask, mask.pointee.sa_family == UInt8(AF_INET) {
                let ipVal = UInt32(bigEndian: addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr })
                let maskVal = UInt32(bigEndian: mask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr })
                if ipVal == localU32 && maskVal != 0 && maskVal < 0xFFFF_FFFE {
                    matchedMaskU32 = maskVal
                    matchedIfIndex = if_nametoindex(ifa.ifa_name)
                    break
                }
            }
            cur = ifa.ifa_next
        }

        guard matchedMaskU32 != 0, matchedIfIndex > 0 else { return nil }
        let networkU32 = localU32 & matchedMaskU32
        let broadcastU32 = networkU32 | (~matchedMaskU32)
        guard broadcastU32 > networkU32 + 1 else { return nil }

        let firstHost = networkU32 &+ 1
        let lastHost = broadcastU32 &- 1
        let totalSpan = UInt64(lastHost - firstHost) + 1
        let cap = UInt64(max(1, maxHosts))

        let startHost: UInt32
        let endHost: UInt32
        if totalSpan <= cap {
            startHost = firstHost
            endHost = lastHost
        } else {
            // 超大子网（如 /16）以本机 IP 为中心取有界窗口，绝不跨出 [firstHost, lastHost]
            let half = UInt32(cap / 2)
            let rawStart = localU32 > firstHost + half ? (localU32 - half) : firstHost
            let rawEnd = UInt64(rawStart) + cap - 1
            if rawEnd > UInt64(lastHost) {
                endHost = lastHost
                startHost = lastHost - UInt32(cap - 1)
            } else {
                startHost = rawStart
                endHost = UInt32(rawEnd)
            }
        }

        var targets: [UInt32] = []
        targets.reserveCapacity(Int(endHost - startHost + 1))
        var h = startHost
        while true {
            if h != localU32 {
                targets.append(h)
            }
            if h == endHost { break }
            h &+= 1
        }
        return (matchedIfIndex, targets)
    }

    private static func warmUpSubnetARPNonBlocking(localIP: String) {
        guard let plan = resolveOnLinkTargetsForIPv4(localIP) else { return }

        let sock = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard sock >= 0 else { return }
        defer { close(sock) }

        var boundIdx = plan.ifIndex
        guard setsockopt(sock, IPPROTO_IP, IP_BOUND_IF, &boundIdx, socklen_t(MemoryLayout<UInt32>.size)) == 0 else {
            return
        }

        let flags = fcntl(sock, F_GETFL, 0)
        _ = fcntl(sock, F_SETFL, flags | O_NONBLOCK)

        var dummy: UInt8 = 0
        for hostU32 in plan.targets {
            var dst = sockaddr_in()
            dst.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            dst.sin_family = sa_family_t(AF_INET)
            dst.sin_port = in_port_t(UInt16(65534).bigEndian)
            dst.sin_addr = in_addr(s_addr: hostU32.bigEndian)
            _ = withUnsafePointer(to: &dst) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    sendto(sock, &dummy, 1, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
    }

    private static func activeBroadcastAddresses() -> (broadcasts: Set<String>, primaryBSD: String) {
        var bcasts: Set<String> = ["255.255.255.255"]
        var primaryBSD = NetworkInfoReader.primaryPhysicalInterface() ?? "en0"
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPtr) == 0, let first = ifaddrPtr else {
            return (bcasts, primaryBSD)
        }
        defer { freeifaddrs(first) }

        var cur: UnsafeMutablePointer<ifaddrs>? = first
        while let p = cur {
            let ifa = p.pointee
            let name = String(cString: ifa.ifa_name)
            if (name.hasPrefix("en") || name.hasPrefix("bridge")),
               let addr = ifa.ifa_addr,
               addr.pointee.sa_family == UInt8(AF_INET) {
                if primaryBSD.isEmpty { primaryBSD = name }
                let flags = Int32(ifa.ifa_flags)
                if (flags & IFF_BROADCAST) != 0, let dst = ifa.ifa_dstaddr, dst.pointee.sa_family == UInt8(AF_INET) {
                    var bcastAddr = dst.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
                    var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                    if inet_ntop(AF_INET, &bcastAddr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil {
                        bcasts.insert(String(cString: buf))
                    }
                } else if let maskPtr = ifa.ifa_netmask, maskPtr.pointee.sa_family == UInt8(AF_INET) {
                    let ipU32 = UInt32(bigEndian: addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr })
                    let maskU32 = UInt32(bigEndian: maskPtr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr })
                    if maskU32 != 0 && maskU32 != UInt32.max {
                        let bc = (ipU32 & maskU32) | (~maskU32)
                        bcasts.insert("\((bc >> 24) & 0xFF).\((bc >> 16) & 0xFF).\((bc >> 8) & 0xFF).\(bc & 0xFF)")
                    }
                }
            }
            cur = ifa.ifa_next
        }
        return (bcasts, primaryBSD)
    }

    private static func isMulticastIPv4(_ ip: String) -> Bool {
        guard let firstOctetStr = ip.split(separator: ".").first,
              let firstOctet = Int(firstOctetStr) else { return false }
        return (224...239).contains(firstOctet)
    }

    private static func parseARPTable(
        localIP: String,
        gatewayIP: String,
        bonjourMap: [String: String],
        bonjourHosts: [BonjourResolvedHost]
    ) -> [LANDeviceItem] {
        let (broadcastIPs, primaryBSD) = activeBroadcastAddresses()
        var items: [LANDeviceItem] = []
        var seenIPs = Set<String>()
        var seenBonjourNames = Set<String>()

        if let out = SafeProcessRunner.run(executable: "/usr/sbin/arp", arguments: ["-an"], timeout: 3.0),
           !out.timedOut,
           let text = String(data: out.stdout, encoding: .utf8) {
            for rawLine in text.split(whereSeparator: \.isNewline) {
                let line = String(rawLine)
                if line.contains("incomplete") { continue }
                // 格式示例: ? (192.168.1.1) at aa:bb:cc:dd:ee:ff on en0 ifscope [ethernet]
                guard let openParen = line.firstIndex(of: "("),
                      let closeParen = line[openParen...].firstIndex(of: ")") else { continue }

                let hostPart = String(line[..<openParen]).trimmingCharacters(in: .whitespaces)
                let ip = String(line[line.index(after: openParen)..<closeParen])
                if isMulticastIPv4(ip) || broadcastIPs.contains(ip) || seenIPs.contains(ip) {
                    continue
                }

                let afterClose = String(line[line.index(after: closeParen)...])
                let tokens = afterClose.split(whereSeparator: \.isWhitespace).map(String.init)
                guard let atIdx = tokens.firstIndex(of: "at"), atIdx + 1 < tokens.count else { continue }
                let mac = tokens[atIdx + 1].lowercased()
                if mac == "ff:ff:ff:ff:ff:ff" || !mac.contains(":") { continue }

                var iface = primaryBSD
                if let onIdx = tokens.firstIndex(of: "on"), onIdx + 1 < tokens.count {
                    iface = tokens[onIdx + 1]
                }
                guard iface.hasPrefix("en") || iface.hasPrefix("bridge") else { continue }

                seenIPs.insert(ip)
                let isGateway = !gatewayIP.isEmpty ? (ip == gatewayIP) : ip.hasSuffix(".1")

                let friendly: String
                if let bName = bonjourMap[ip], !bName.isEmpty {
                    friendly = bName
                    seenBonjourNames.insert(bName.lowercased())
                } else if hostPart != "?" && !hostPart.isEmpty {
                    friendly = hostPart
                } else if isGateway {
                    let oui = OUIVendorLookup.identify(mac: mac, ip: ip, isGateway: true)
                    friendly = oui.isEmpty ? "局域网网关 / 路由器" : oui
                } else {
                    let oui = OUIVendorLookup.identify(mac: mac, ip: ip, isGateway: false)
                    friendly = !oui.isEmpty ? oui : (vendorHint(forMAC: mac) ?? "同网终端设备")
                }

                let hint: String
                if ip == localIP {
                    hint = "本机"
                } else if isGateway {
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
        }

        // 合并仅通过 IPv6 / mDNS 广播在线但未出现在 IPv4 ARP 表中的 Apple / 智能家居设备
        for bHost in bonjourHosts {
            if !bHost.ipv4.isEmpty && (seenIPs.contains(bHost.ipv4) || bHost.ipv4 == localIP) {
                continue
            }
            let lowerName = bHost.name.lowercased()
            guard !seenBonjourNames.contains(lowerName) else { continue }
            let chosenAddr = !bHost.ipv4.isEmpty ? bHost.ipv4 : (!bHost.ipv6.isEmpty ? bHost.ipv6 : bHost.hostName)
            guard !chosenAddr.isEmpty, !seenIPs.contains(chosenAddr) else { continue }
            seenIPs.insert(chosenAddr)
            seenBonjourNames.insert(lowerName)
            items.append(LANDeviceItem(
                ipAddress: chosenAddr,
                macAddress: "mDNS",
                interfaceName: primaryBSD,
                displayName: bHost.name,
                isGatewayOrSelfHint: ""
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
