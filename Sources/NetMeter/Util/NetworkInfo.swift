import CoreWLAN
import Darwin
import Foundation
import SystemConfiguration

struct NetworkSummary: Equatable, Sendable {
    var networkTitle: String      // 如 Wi-Fi SSID / "Wi-Fi" / "以太网" / "未连接"
    var interfaceName: String     // 如 "en0"
    var localIP: String           // 如 "192.168.1.100" 或 IPv6-only 下的全局单播 IPv6
    var isWiFi: Bool
    var ssid: String = ""

    static let placeholder = NetworkSummary(
        networkTitle: "正在检测网络…",
        interfaceName: "en0",
        localIP: "—",
        isWiFi: false,
        ssid: ""
    )
}

enum NetworkInfoReader {
    static func primaryPhysicalInterface() -> String? {
        guard let store = SCDynamicStoreCreate(nil, "NetMeter.PrimaryIface" as CFString, nil, nil) else {
            return nil
        }
        for key in ["State:/Network/Global/IPv4", "State:/Network/Global/IPv6"] {
            if let dict = SCDynamicStoreCopyValue(store, key as CFString) as? [String: Any],
               let iface = dict["PrimaryInterface"] as? String,
               Counters.isCounted(iface) {
                return iface
            }
        }
        return nil
    }

    static func isWiFiInterface(_ bsdName: String, hwPorts: [String: String]? = nil) -> Bool {
        let map = hwPorts ?? hardwarePortMap()
        let rawPort = (map[bsdName] ?? "").replacingOccurrences(of: "\u{2011}", with: "-")
        if rawPort.localizedCaseInsensitiveContains("wi-fi")
            || rawPort.localizedCaseInsensitiveContains("wifi")
            || rawPort.localizedCaseInsensitiveContains("airport")
            || rawPort.contains("无线") {
            return true
        }
        if let names = CWWiFiClient.shared().interfaceNames(), names.contains(bsdName) {
            return true
        }
        if CWWiFiClient.shared().interface(withName: bsdName) != nil {
            return true
        }
        return false
    }

    static func current() -> NetworkSummary {
        let v4Addrs = activeIPv4Interfaces()
        let addrs = !v4Addrs.isEmpty ? v4Addrs : activeGlobalIPv6Interfaces()
        let hwPorts = hardwarePortMap()
        let primaryIface = primaryPhysicalInterface()

        // 优先匹配系统主路由物理网卡（PrimaryInterface），其次按 en0, en1... 稳定回退
        let preferred = addrs.sorted { a, b in
            if let p = primaryIface {
                if a.name == p && b.name != p { return true }
                if b.name == p && a.name != p { return false }
            }
            if a.name == "en0" && b.name != "en0" { return true }
            if b.name == "en0" && a.name != "en0" { return false }
            return a.name < b.name
        }.first

        guard let active = preferred else {
            return NetworkSummary(networkTitle: "未连接网络", interfaceName: "—", localIP: "—", isWiFi: false)
        }

        let portType = (hwPorts[active.name] ?? "").replacingOccurrences(of: "\u{2011}", with: "-")
        let isWiFi = isWiFiInterface(active.name, hwPorts: hwPorts)
            || (active.name == "en0" && active.ip.hasPrefix("172.20.10."))

        var title = "以太网"
        var currentSSID = ""
        if isWiFi {
            let detectedSSID = CWWiFiClient.shared().interface(withName: active.name)?.ssid() ?? ""
            let fallbackSSID = detectedSSID.isEmpty ? LocationDetector.lookupIPConfigSSID(interfaceName: active.name) : detectedSSID
            if !fallbackSSID.isEmpty {
                currentSSID = fallbackSSID
                title = fallbackSSID
            } else {
                title = "Wi-Fi"
            }
        } else if portType.localizedCaseInsensitiveContains("Thunderbolt") || portType.contains("雷雳") {
            title = "雷雳以太网"
        } else if active.name.hasPrefix("pdp_ip") {
            title = "蜂窝移动网络"
        }

        return NetworkSummary(
            networkTitle: title,
            interfaceName: active.name,
            localIP: active.ip,
            isWiFi: isWiFi,
            ssid: currentSSID
        )
    }

    private static func activeIPv4Interfaces() -> [(name: String, ip: String)] {
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPtr) == 0, let first = ifaddrPtr else { return [] }
        defer { freeifaddrs(first) }

        var result: [(String, String)] = []
        var seen = Set<String>()
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = ptr {
            let flags = Int32(cur.pointee.ifa_flags)
            let isUp = (flags & IFF_UP) != 0 && (flags & IFF_RUNNING) != 0 && (flags & IFF_LOOPBACK) == 0
            if isUp, let addr = cur.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) {
                let name = String(cString: cur.pointee.ifa_name)
                if (name.hasPrefix("en") || name.hasPrefix("pdp_ip")), !seen.contains(name) {
                    var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    if getnameinfo(
                        addr,
                        socklen_t(addr.pointee.sa_len),
                        &hostname,
                        socklen_t(hostname.count),
                        nil,
                        0,
                        NI_NUMERICHOST
                    ) == 0 {
                        let ip = String(cString: hostname)
                        if !ip.hasPrefix("169.254.") && !ip.hasPrefix("127.") {
                            seen.insert(name)
                            result.append((name, ip))
                        }
                    }
                }
            }
            ptr = cur.pointee.ifa_next
        }
        return result
    }

    /// 纯 IPv6 网络环境兜底：提取处于活跃状态且持有全局单播 IPv6 地址 (2000::/3，排除 Fake-IPv6) 的物理/蜂窝网卡
    private static func activeGlobalIPv6Interfaces() -> [(name: String, ip: String)] {
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPtr) == 0, let first = ifaddrPtr else { return [] }
        defer { freeifaddrs(first) }

        var result: [(String, String)] = []
        var seen = Set<String>()
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = ptr {
            let flags = Int32(cur.pointee.ifa_flags)
            let isUp = (flags & IFF_UP) != 0 && (flags & IFF_RUNNING) != 0 && (flags & IFF_LOOPBACK) == 0
            if isUp, let addr = cur.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET6) {
                let name = String(cString: cur.pointee.ifa_name)
                if (name.hasPrefix("en") || name.hasPrefix("pdp_ip")), !seen.contains(name) {
                    var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    if getnameinfo(
                        addr,
                        socklen_t(addr.pointee.sa_len),
                        &hostname,
                        socklen_t(hostname.count),
                        nil,
                        0,
                        NI_NUMERICHOST
                    ) == 0 {
                        let raw = String(cString: hostname)
                        let clean = String(raw.split(separator: "%", maxSplits: 1).first ?? Substring(raw)).lowercased()
                        if !LANClassifier.isPrivateV6(clean) && !LANClassifier.isFakeIP(clean, isV6: true) {
                            seen.insert(name)
                            result.append((name, clean))
                        }
                    }
                }
            }
            ptr = cur.pointee.ifa_next
        }
        return result
    }

    static func hardwarePortMap() -> [String: String] {
        guard let list = SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] else { return [:] }
        var map: [String: String] = [:]
        for iface in list {
            if let bsd = SCNetworkInterfaceGetBSDName(iface) as String?,
               let type = SCNetworkInterfaceGetInterfaceType(iface) as String? {
                if type == (kSCNetworkInterfaceTypeIEEE80211 as String) {
                    map[bsd] = "Wi-Fi"
                } else if let disp = SCNetworkInterfaceGetLocalizedDisplayName(iface) as String? {
                    map[bsd] = disp.replacingOccurrences(of: "\u{2011}", with: "-")
                } else {
                    map[bsd] = type
                }
            }
        }
        return map
    }
}
