import CoreWLAN
import Darwin
import Foundation
import SystemConfiguration

/// A7 网络位置识别器（通过默认网关 MAC 稳定锚定物理网络身份，避免定位权限变更前后 SSID 脱敏状态切换导致同一路由器拆分为两个位置）
struct DetectedNetworkLocation: Equatable, Sendable {
    let locationId: String
    let suggestedName: String
    let ssid: String
    let gatewayIP: String
    let gatewayMAC: String
    let interfaceName: String
    let isHotspotLikely: Bool
}

enum LocationDetector {
    static func detectCurrent() -> DetectedNetworkLocation {
        let summary = NetworkInfoReader.current()
        guard summary.interfaceName != "—", summary.localIP != "—" else {
            return DetectedNetworkLocation(
                locationId: "loc_offline",
                suggestedName: "未连接网络",
                ssid: "",
                gatewayIP: "",
                gatewayMAC: "",
                interfaceName: "—",
                isHotspotLikely: false
            )
        }

        let (gwIP, gwIface, fallbackMAC) = physicalGateway(preferredInterface: summary.interfaceName, localIP: summary.localIP)
        let iface = gwIface.isEmpty ? summary.interfaceName : gwIface
        let rawMAC: String = {
            if !fallbackMAC.isEmpty { return fallbackMAC }
            return gwIP.isEmpty ? "" : lookupARPMAC(for: gwIP, interfaceName: iface)
        }()
        let gwMAC = rawMAC.isEmpty ? "" : normalizeMAC(rawMAC.lowercased())
        let ssid: String = {
            if summary.isWiFi {
                if summary.networkTitle != "Wi-Fi" && summary.networkTitle != "Wi‑Fi" && !summary.networkTitle.isEmpty {
                    return summary.networkTitle
                }
                return lookupIPConfigSSID(interfaceName: iface)
            }
            return ""
        }()

        let isHotspot = ssid.localizedCaseInsensitiveContains("iPhone")
            || ssid.localizedCaseInsensitiveContains("Android")
            || ssid.localizedCaseInsensitiveContains("Hotspot")
            || gwIP.hasPrefix("172.20.10.")
            || summary.localIP.hasPrefix("172.20.10.")
            || iface.hasPrefix("pdp_ip")

        // 关键：当已获取网关物理 MAC 时，仅以 gwMAC 生成稳定位置指纹（不拼接 ssid），杜绝定位权限授权前后 SSID 从空变为真实名称时分裂位置 ID
        let fingerprint: String
        if !gwMAC.isEmpty {
            fingerprint = gwMAC
        } else if !gwIP.isEmpty {
            fingerprint = "\(iface)|\(gwIP)|\(ssid)"
        } else {
            fingerprint = "\(iface)|\(summary.localIP)"
        }

        let locId = "loc_" + stableShortHash(fingerprint)
        let suggested: String
        if isHotspot {
            suggested = ssid.isEmpty || ssid == "Wi-Fi" || ssid == "Wi‑Fi" ? "手机热点" : "热点 (\(ssid))"
        } else if summary.isWiFi && !ssid.isEmpty && ssid != "Wi-Fi" && ssid != "Wi‑Fi" {
            suggested = ssid
        } else if !gwMAC.isEmpty {
            let shortMAC = String(gwMAC.suffix(5))
            suggested = "\(summary.networkTitle) (网关 \(shortMAC))"
        } else {
            suggested = "\(summary.networkTitle) 网络"
        }

        return DetectedNetworkLocation(
            locationId: locId,
            suggestedName: suggested,
            ssid: ssid,
            gatewayIP: gwIP,
            gatewayMAC: gwMAC,
            interfaceName: iface,
            isHotspotLikely: isHotspot
        )
    }

    /// 供实时诊断面板零开销查询当前默认物理网关 IP
    static func currentGatewayIP(preferredInterface: String = "en0", localIP: String = "") -> String {
        let hit = physicalGateway(preferredInterface: preferredInterface, localIP: localIP)
        return hit.ip
    }

    /// 当用户授予 CoreLocation 权限后立即清除 `<redacted>` 负缓存，确保无需等待 5 分钟即可读取真实 SSID
    static func clearRedactedSSIDCache() {
        redactedLock.lock()
        redactedSSIDCache.removeAll()
        redactedLock.unlock()
    }

    /// 优先通过内核 sysctl(NET_RT_DUMP) 零子进程开销直读物理网卡 (en*) 的真实 default 网关 IP 与 ARP 二层 MAC
    private static func physicalGateway(preferredInterface: String, localIP: String) -> (ip: String, iface: String, mac: String) {
        if let kernelHit = gatewayFromKernelSysctl(preferredInterface: preferredInterface, localIP: localIP),
           !kernelHit.mac.isEmpty {
            return kernelHit
        }

        if let routeHit = gatewayFromNetstatRoutingTable(preferredInterface: preferredInterface),
           !routeHit.ip.isEmpty {
            let mac = !routeHit.mac.isEmpty ? routeHit.mac : lookupARPMAC(for: routeHit.ip, interfaceName: routeHit.iface)
            if !mac.isEmpty {
                return (routeHit.ip, routeHit.iface, mac)
            }
        }

        if let store = SCDynamicStoreCreate(nil, "NetMeter" as CFString, nil, nil) {
            if let globalDict = SCDynamicStoreCopyValue(store, "State:/Network/Global/IPv4" as CFString) as? [String: Any] {
                let router = (globalDict["Router"] as? String) ?? ""
                let primaryIface = (globalDict["PrimaryInterface"] as? String) ?? ""
                if !router.isEmpty, Counters.isCounted(primaryIface), !LANClassifier.isFakeIP(router, isV6: false) {
                    let mac = lookupARPMAC(for: router, interfaceName: primaryIface)
                    if !mac.isEmpty {
                        return (router, primaryIface, mac)
                    }
                }
            }

            if let keys = SCDynamicStoreCopyKeyList(store, "State:/Network/Service/.*/IPv4" as CFString) as? [String] {
                for k in keys {
                    guard let dict = SCDynamicStoreCopyValue(store, k as CFString) as? [String: Any] else { continue }
                    let iface = (dict["InterfaceName"] as? String) ?? ""
                    let router = (dict["Router"] as? String) ?? ""
                    guard !router.isEmpty, Counters.isCounted(iface), !LANClassifier.isFakeIP(router, isV6: false) else { continue }
                    let mac = lookupARPMAC(for: router, interfaceName: iface)
                    if !mac.isEmpty {
                        return (router, iface, mac)
                    }
                }
            }
        }

        // 兜底：从本机同子网 ARP 表查找 .1 或 .254 网关条目
        let octets = localIP.split(separator: ".")
        if octets.count >= 3 {
            let prefix = "\(octets[0]).\(octets[1]).\(octets[2])"
            for suffix in ["1", "254"] {
                let candIP = "\(prefix).\(suffix)"
                let mac = lookupARPMAC(for: candIP, interfaceName: preferredInterface)
                if !mac.isEmpty {
                    return (candIP, preferredInterface, mac)
                }
            }
        }
        return ("", preferredInterface, "")
    }

    private static func gatewayFromKernelSysctl(preferredInterface: String, localIP: String) -> (ip: String, iface: String, mac: String)? {
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, AF_INET, NET_RT_DUMP, 0]
        var len = 0
        guard sysctl(&mib, 6, nil, &len, nil, 0) == 0, len > 0 else { return nil }
        var buf = [UInt8](repeating: 0, count: len)
        guard sysctl(&mib, 6, &buf, &len, nil, 0) == 0 else { return nil }

        var defaultRoutes: [(iface: String, gwIP: String)] = []
        var arpMACByIP: [String: String] = [:]

        buf.withUnsafeBytes { raw in
            var off = 0
            while off + MemoryLayout<rt_msghdr>.size <= len {
                let rtm = raw.loadUnaligned(fromByteOffset: off, as: rt_msghdr.self)
                let msglen = Int(rtm.rtm_msglen)
                if msglen <= 0 { break }

                let addrs = rtm.rtm_addrs
                var saOff = off + MemoryLayout<rt_msghdr>.size
                var dstIP: String? = nil
                var dstIsZero = false
                var netmaskIsZero = false
                var gwIP: String? = nil
                var gwMAC: String? = nil

                for i in 0..<8 {
                    guard (addrs & (1 << i)) != 0, saOff + 2 <= off + msglen else { continue }
                    let saLen = Int(raw[saOff])
                    let saFam = Int32(raw[saOff + 1])

                    if i == 0 && saFam == AF_INET && saOff + MemoryLayout<sockaddr_in>.size <= off + msglen {
                        let sin = raw.loadUnaligned(fromByteOffset: saOff, as: sockaddr_in.self)
                        if sin.sin_addr.s_addr == 0 { dstIsZero = true }
                        var a = sin.sin_addr
                        var cbuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                        inet_ntop(AF_INET, &a, &cbuf, socklen_t(INET_ADDRSTRLEN))
                        dstIP = String(cString: cbuf)
                    } else if i == 1 {
                        if saFam == AF_INET && saOff + MemoryLayout<sockaddr_in>.size <= off + msglen {
                            let sin = raw.loadUnaligned(fromByteOffset: saOff, as: sockaddr_in.self)
                            var a = sin.sin_addr
                            var cbuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                            inet_ntop(AF_INET, &a, &cbuf, socklen_t(INET_ADDRSTRLEN))
                            gwIP = String(cString: cbuf)
                        } else if saFam == AF_LINK && saOff + 8 <= off + msglen {
                            let nlen = Int(raw[saOff + 5])
                            let alen = Int(raw[saOff + 6])
                            let llOff = saOff + 8 + nlen
                            if alen == 6 && llOff + 6 <= off + msglen {
                                let bytes = (0..<6).map { raw[llOff + $0] }
                                let isAllZero = bytes.allSatisfy { $0 == 0 }
                                let isBroadcast = bytes.allSatisfy { $0 == 0xFF }
                                let isMulticast = bytes[0] == 0x01 && bytes[1] == 0x00 && bytes[2] == 0x5E
                                if !isAllZero && !isBroadcast && !isMulticast {
                                    gwMAC = bytes.map { String(format: "%02x", $0) }.joined(separator: ":")
                                }
                            }
                        }
                    } else if i == 2 {
                        if saLen == 0 {
                            netmaskIsZero = true
                        } else if saFam == AF_INET && saOff + 8 <= off + msglen {
                            let sin = raw.loadUnaligned(fromByteOffset: saOff, as: sockaddr_in.self)
                            if sin.sin_addr.s_addr == 0 { netmaskIsZero = true }
                        }
                    }

                    let adv = saLen == 0 ? 4 : ((saLen + 3) & ~3)
                    saOff += adv
                }

                var nb = [CChar](repeating: 0, count: Int(IF_NAMESIZE) + 1)
                let ifName = if_indextoname(UInt32(rtm.rtm_index), &nb) != nil ? String(cString: nb) : ""

                if dstIsZero, (netmaskIsZero || (addrs & (1 << 2)) == 0), (rtm.rtm_flags & RTF_GATEWAY) != 0,
                   let gw = gwIP, Counters.isCounted(ifName), !LANClassifier.isFakeIP(gw, isV6: false) {
                    defaultRoutes.append((ifName, gw))
                }
                if let d = dstIP, let mac = gwMAC, Counters.isCounted(ifName), d != localIP {
                    arpMACByIP[d] = mac
                }

                off += msglen
            }
        }

        if let best = defaultRoutes.first(where: { $0.iface == preferredInterface }) ?? defaultRoutes.first,
           let mac = arpMACByIP[best.gwIP], !mac.isEmpty {
            return (best.gwIP, best.iface, mac)
        }

        let octets = localIP.split(separator: ".")
        if octets.count >= 3 {
            let prefix = "\(octets[0]).\(octets[1]).\(octets[2])"
            for suffix in ["1", "254"] {
                let cand = "\(prefix).\(suffix)"
                if let mac = arpMACByIP[cand], !mac.isEmpty {
                    return (cand, preferredInterface, mac)
                }
            }
        }
        return nil
    }

    private static func gatewayFromNetstatRoutingTable(preferredInterface: String) -> (ip: String, iface: String, mac: String)? {
        guard let out = SafeProcessRunner.run(executable: "/usr/sbin/netstat", arguments: ["-rn", "-f", "inet"], timeout: 2.5),
              !out.timedOut,
              let text = String(data: out.stdout, encoding: .utf8) else {
            return nil
        }

        var defaultRoutes: [(ip: String, iface: String)] = []
        var ipToMAC: [String: String] = [:]

        for line in text.split(whereSeparator: \.isNewline) {
            let cols = line.split(whereSeparator: \.isWhitespace).map(String.init)
            guard cols.count >= 4 else { continue }
            let dest = cols[0]
            let gw = cols[1]
            let netif = cols[3]

            if dest == "default", Counters.isCounted(netif), gw.contains("."), !LANClassifier.isFakeIP(gw, isV6: false) {
                defaultRoutes.append((gw, netif))
            } else if dest.contains("."), !dest.contains("/"), Counters.isCounted(netif) {
                let segs = gw.lowercased().split(separator: ":")
                if segs.count == 6 && segs.allSatisfy({ !$0.isEmpty && $0.count <= 2 && $0.allSatisfy(\.isHexDigit) }) {
                    let norm = normalizeMAC(gw.lowercased())
                    if norm != "ff:ff:ff:ff:ff:ff" && !norm.hasPrefix("01:00:5e:") {
                        ipToMAC[dest] = norm
                    }
                }
            }
        }

        if let preferred = defaultRoutes.first(where: { $0.iface == preferredInterface }) ?? defaultRoutes.first {
            return (preferred.ip, preferred.iface, ipToMAC[preferred.ip] ?? "")
        }
        return nil
    }

    private static func lookupARPMAC(for ip: String, interfaceName: String) -> String {
        if let out = SafeProcessRunner.run(executable: "/usr/sbin/arp", arguments: ["-n", ip], timeout: 2.0),
           !out.timedOut,
           let text = String(data: out.stdout, encoding: .utf8),
           let mac = extractMAC(fromARPOutput: text, matchingIP: ip, interfaceName: interfaceName) {
            return mac
        }
        if let out = SafeProcessRunner.run(executable: "/usr/sbin/arp", arguments: ["-an"], timeout: 2.0),
           !out.timedOut,
           let text = String(data: out.stdout, encoding: .utf8),
           let mac = extractMAC(fromARPOutput: text, matchingIP: ip, interfaceName: interfaceName) {
            return mac
        }
        return ""
    }

    private static func extractMAC(fromARPOutput text: String, matchingIP ip: String, interfaceName: String) -> String? {
        for line in text.split(whereSeparator: \.isNewline) {
            let s = String(line)
            guard s.contains("(\(ip))") else { continue }
            if !interfaceName.isEmpty && interfaceName != "—" && s.contains(" on ") && !s.contains(" on \(interfaceName)") {
                continue
            }
            let tokens = s.split(whereSeparator: \.isWhitespace).map(String.init)
            if let atIdx = tokens.firstIndex(of: "at"), atIdx + 1 < tokens.count {
                let mac = tokens[atIdx + 1].lowercased()
                if mac.contains(":") && !mac.contains("incomplete") && mac != "ff:ff:ff:ff:ff:ff" {
                    return normalizeMAC(mac)
                }
            }
        }
        return nil
    }

    private static let redactedLock = NSLock()
    private static var redactedSSIDCache: [String: TimeInterval] = [:]

    static func lookupIPConfigSSID(interfaceName: String) -> String {
        guard !interfaceName.isEmpty, interfaceName != "—" else { return "" }
        let now = Date().timeIntervalSince1970
        redactedLock.lock()
        if let lastTs = redactedSSIDCache[interfaceName], now - lastTs < 300.0 {
            redactedLock.unlock()
            return ""
        }
        redactedLock.unlock()

        guard let out = SafeProcessRunner.run(executable: "/usr/sbin/ipconfig", arguments: ["getsummary", interfaceName], timeout: 1.5),
              !out.timedOut,
              let text = String(data: out.stdout, encoding: .utf8) else {
            return ""
        }
        for line in text.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("SSID : ") {
                let val = String(trimmed.dropFirst("SSID : ".count)).trimmingCharacters(in: .whitespaces)
                if val.contains("<redacted>") {
                    // 未授予定位权限时 macOS 14.4+ 固定返回 <redacted>，缓存 5 分钟避免后台每周期无意义派生 ipconfig 子进程
                    redactedLock.lock()
                    redactedSSIDCache[interfaceName] = now
                    redactedLock.unlock()
                    return ""
                }
                if !val.isEmpty {
                    return val
                }
            }
        }
        return ""
    }

    private static func normalizeMAC(_ raw: String) -> String {
        raw.split(separator: ":").map { seg in
            seg.count == 1 ? "0\(seg)" : String(seg)
        }.joined(separator: ":")
    }

    private static func stableShortHash(_ s: String) -> String {
        var h: UInt64 = 1469598103934665603
        for byte in s.utf8 {
            h ^= UInt64(byte)
            h &*= 1099511628211
        }
        return String(format: "%012llx", h & 0xFFFFFFFFFFFF)
    }
}
