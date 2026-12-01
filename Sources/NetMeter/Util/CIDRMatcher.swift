import Darwin
import Foundation

struct CIDRRule: Equatable, Codable, Identifiable, Sendable {
    var id: String { raw }
    let raw: String
    let isIPv6: Bool
    let prefixLength: Int
    // IPv4: network bits in host byte order
    let v4Network: UInt32
    let v4Mask: UInt32
    // IPv6: 16 bytes
    let v6Bytes: [UInt8]

    static func parse(_ input: String) -> CIDRRule? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let parts = trimmed.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2, let prefix = Int(parts[1]) else { return nil }
        let ipStr = parts[0]

        if ipStr.contains(":") {
            guard (0...128).contains(prefix) else { return nil }
            var addr = in6_addr()
            guard inet_pton(AF_INET6, ipStr, &addr) == 1 else { return nil }
            let bytes = withUnsafeBytes(of: &addr) { Array($0) }
            let normalized = "\(ipStr.lowercased())/\(prefix)"
            return CIDRRule(raw: normalized, isIPv6: true, prefixLength: prefix, v4Network: 0, v4Mask: 0, v6Bytes: bytes)
        } else {
            guard (0...32).contains(prefix) else { return nil }
            var addr = in_addr()
            guard inet_pton(AF_INET, ipStr, &addr) == 1 else { return nil }
            let hostOrder = UInt32(bigEndian: addr.s_addr)
            let mask: UInt32 = prefix == 0 ? 0 : (~UInt32(0) << (32 - prefix))
            let net = hostOrder & mask
            let nAddr = in_addr(s_addr: net.bigEndian)
            var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            var copy = nAddr
            inet_ntop(AF_INET, &copy, &buf, socklen_t(INET_ADDRSTRLEN))
            let canonicalIP = String(cString: buf)
            return CIDRRule(raw: "\(canonicalIP)/\(prefix)", isIPv6: false, prefixLength: prefix, v4Network: net, v4Mask: mask, v6Bytes: [])
        }
    }

    func matchesIPv4(_ hostOrderIP: UInt32) -> Bool {
        guard !isIPv6 else { return false }
        return (hostOrderIP & v4Mask) == v4Network
    }

    func matchesIPv6(_ addrBytes: [UInt8]) -> Bool {
        guard isIPv6, addrBytes.count == 16, v6Bytes.count == 16 else { return false }
        let fullBytes = prefixLength / 8
        let remBits = prefixLength % 8
        for i in 0..<fullBytes {
            if addrBytes[i] != v6Bytes[i] { return false }
        }
        if remBits > 0 {
            let mask: UInt8 = 0xFF << (8 - remBits)
            if (addrBytes[fullBytes] & mask) != (v6Bytes[fullBytes] & mask) { return false }
        }
        return true
    }
}

/// 局域网/私有地址分类器（支持 tcp4/udp4/quic4 与 tcp6/udp6/quic6/icmp6、同链路 IPv6 /64 子网及自定义 CIDR 网段）
enum LANClassifier {
    /// 解析 nettop 连接字段，如 "tcp4 192.168.1.2:5000<->1.2.3.4:443"、"quic6 fe80::1%en0.64620<->fe80::2%en0.64620"
    struct ParsedFlow: Sendable {
        let proto: String
        let localEndpoint: String
        let localPort: String
        let remoteAddress: String
        let remotePort: String
        let isIPv6: Bool
        let isWildcard: Bool
    }

    private static let onLinkLock = NSLock()
    private static var cachedOnLinkV6Rules: [CIDRRule] = []
    private static var cachedOnLinkAt: TimeInterval = 0

    private static func detectIsIPv6(proto: String, endpointSample: String) -> Bool {
        let lp = proto.lowercased()
        if lp.contains("6") { return true }
        if lp.contains("4") { return false }
        var colons = 0
        for ch in endpointSample {
            if ch == ":" {
                colons += 1
                if colons >= 2 { return true }
            }
        }
        return false
    }

    static func parseFlow(_ flow: String) -> ParsedFlow? {
        let spaceIdx = flow.firstIndex(of: " ")
        let proto: Substring
        let rest: Substring
        if let idx = spaceIdx {
            proto = flow[..<idx]
            rest = flow[flow.index(after: idx)...]
        } else {
            proto = "ip"
            rest = flow[...]
        }

        guard let arrowRange = rest.range(of: "<->") else { return nil }
        let localPart = String(rest[..<arrowRange.lowerBound])
        let rawRemote = String(rest[arrowRange.upperBound...])
        let isV6 = detectIsIPv6(proto: String(proto), endpointSample: String(rest))
        let (localHost, localPort) = splitEndpoint(localPart, isV6: isV6)
        if rawRemote.hasPrefix("*") {
            return ParsedFlow(
                proto: proto.uppercased(),
                localEndpoint: localHost,
                localPort: localPort,
                remoteAddress: "*",
                remotePort: "*",
                isIPv6: isV6,
                isWildcard: true
            )
        }
        let (remoteHost, remotePort) = splitEndpoint(rawRemote, isV6: isV6)
        return ParsedFlow(
            proto: proto.uppercased(),
            localEndpoint: localHost,
            localPort: localPort,
            remoteAddress: remoteHost,
            remotePort: remotePort,
            isIPv6: isV6,
            isWildcard: false
        )
    }

    private static func splitEndpoint(_ ep: String, isV6: Bool) -> (host: String, port: String) {
        var host = ep
        var port = ""
        if isV6 {
            if let sep = host.lastIndex(of: ".") {
                let candidate = String(host[host.index(after: sep)...])
                if candidate == "*" || (!candidate.isEmpty && candidate.allSatisfy(\.isNumber)) {
                    port = candidate
                    host = String(host[..<sep])
                }
            }
        } else {
            if let sep = host.lastIndex(of: ":") {
                port = String(host[host.index(after: sep)...])
                host = String(host[..<sep])
            }
        }
        if let pct = host.firstIndex(of: "%") {
            host = String(host[..<pct])
        }
        return (host, port)
    }

    static func isLAN(flow: String, customRules: [CIDRRule] = []) -> Bool {
        guard let parsed = parseFlow(flow) else { return false }
        return isLAN(parsed: parsed, customRules: customRules)
    }

    static func isLAN(parsed: ParsedFlow?, customRules: [CIDRRule] = []) -> Bool {
        guard let parsed else { return false }
        if parsed.isWildcard || parsed.remoteAddress.hasPrefix("*") { return true }
        return isLANAddress(parsed.remoteAddress, isV6: parsed.isIPv6, customRules: customRules)
    }

    static func isLANAddress(_ remote: String, isV6: Bool, customRules: [CIDRRule] = []) -> Bool {
        if remote.isEmpty || remote.hasPrefix("*") { return true }
        if isV6 {
            if isPrivateV6(remote) { return true }
            let l = remote.lowercased()
            if l.hasPrefix("::ffff:") {
                let v4Part = String(l.dropFirst(7))
                if isPrivateV4(v4Part) { return true }
                if !customRules.isEmpty && matchesCustomV4(v4Part, rules: customRules) { return true }
                return false
            }
            var addr6 = in6_addr()
            if inet_pton(AF_INET6, remote, &addr6) == 1 {
                let bytes = withUnsafeBytes(of: &addr6) { Array($0) }
                // 同物理接口下的全局 IPv6 同链路 /64 子网（如家庭内网 Apple 设备间 replicatord 直连）归为局域网
                for onLink in localOnLinkV6Rules() where onLink.matchesIPv6(bytes) {
                    return true
                }
                for r in customRules where r.isIPv6 {
                    if r.matchesIPv6(bytes) { return true }
                }
            }
            return false
        } else {
            if isPrivateV4(remote) { return true }
            if !customRules.isEmpty && matchesCustomV4(remote, rules: customRules) {
                return true
            }
            return false
        }
    }

    /// 读取本机物理网卡 (en*) 上的全局单播 IPv6 同链路子网前缀（如 2001:db8:1000:2000::/64），每 15 秒刷新缓存
    static func localOnLinkV6Rules() -> [CIDRRule] {
        let now = Date().timeIntervalSince1970
        onLinkLock.lock()
        if now - cachedOnLinkAt < 15.0 {
            let rules = cachedOnLinkV6Rules
            onLinkLock.unlock()
            return rules
        }
        onLinkLock.unlock()

        var rules: [CIDRRule] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        if getifaddrs(&ifaddr) == 0, let first = ifaddr {
            defer { freeifaddrs(first) }
            var ptr: UnsafeMutablePointer<ifaddrs>? = first
            while let cur = ptr {
                let flags = cur.pointee.ifa_flags
                let isUp = (flags & UInt32(IFF_UP)) != 0 && (flags & UInt32(IFF_LOOPBACK)) == 0
                let name = String(cString: cur.pointee.ifa_name)
                if isUp, Counters.isCounted(name),
                   let sa = cur.pointee.ifa_addr, sa.pointee.sa_family == sa_family_t(AF_INET6) {
                    let sin6 = sa.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee }
                    var addrCopy = sin6.sin6_addr
                    let addrBytes = withUnsafeBytes(of: &addrCopy) { Array($0) }
                    // 仅限全局单播 2000::/3，排除 2001:2::/48 测试/Fake-IP 段
                    let isGlobalUnicast = (addrBytes[0] & 0xE0) == 0x20
                    let isBenchmarkFake = (addrBytes[0] == 0x20 && addrBytes[1] == 0x01 && addrBytes[2] == 0x00 && addrBytes[3] == 0x02)
                    if isGlobalUnicast && !isBenchmarkFake {
                        var prefixLen = 64
                        if let maskSa = cur.pointee.ifa_netmask, maskSa.pointee.sa_family == sa_family_t(AF_INET6) {
                            let mask6 = maskSa.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee }
                            var maskCopy = mask6.sin6_addr
                            let maskBytes = withUnsafeBytes(of: &maskCopy) { Array($0) }
                            var bits = 0
                            outer: for b in maskBytes {
                                if b == 0xFF {
                                    bits += 8
                                } else {
                                    for shift in stride(from: 7, through: 0, by: -1) {
                                        if (b & (1 << shift)) != 0 { bits += 1 } else { break outer }
                                    }
                                    break outer
                                }
                            }
                            if bits >= 48 && bits <= 120 {
                                prefixLen = bits
                            }
                        }
                        rules.append(CIDRRule(
                            raw: "onlink-\(name)/\(prefixLen)",
                            isIPv6: true,
                            prefixLength: prefixLen,
                            v4Network: 0,
                            v4Mask: 0,
                            v6Bytes: addrBytes
                        ))
                    }
                }
                ptr = cur.pointee.ifa_next
            }
        }

        onLinkLock.lock()
        cachedOnLinkV6Rules = rules
        cachedOnLinkAt = now
        onLinkLock.unlock()
        return rules
    }

    private static func matchesCustomV4(_ s: String, rules: [CIDRRule]) -> Bool {
        var addr4 = in_addr()
        guard inet_pton(AF_INET, s, &addr4) == 1 else { return false }
        let hostOrder = UInt32(bigEndian: addr4.s_addr)
        for r in rules where !r.isIPv6 {
            if r.matchesIPv4(hostOrder) { return true }
        }
        return false
    }

    /// 完整保留已验证的 IPv4 私网/回环/链路本地/组播/广播判断
    static func isPrivateV4(_ s: String) -> Bool {
        let o = s.split(separator: ".").compactMap { Int($0) }
        guard o.count == 4 else { return false }
        switch (o[0], o[1]) {
        case (10, _), (127, _), (192, 168), (169, 254): return true
        case (172, 16...31): return true
        case (0, _): return true
        default: return o[0] >= 224   // 组播 / 广播
        }
    }

    /// 完整保留已验证的 IPv6 回环/v4映射/链路本地 fe80::/10 / ULA fc00::/7 / 组播 ff00::/8 判断
    static func isPrivateV6(_ s: String) -> Bool {
        let l = s.lowercased()
        if l == "::1" || l == "::" { return true }
        if l.hasPrefix("::ffff:") { return isPrivateV4(String(l.dropFirst(7))) }
        guard let first = l.split(separator: ":", omittingEmptySubsequences: false).first,
              let v = UInt16(first, radix: 16) else { return false }
        return (v & 0xffc0) == 0xfe80      // 链路本地 fe80::/10
            || (v & 0xfe00) == 0xfc00      // 唯一本地 fc00::/7
            || (v & 0xff00) == 0xff00      // 组播 ff00::/8
    }
}
