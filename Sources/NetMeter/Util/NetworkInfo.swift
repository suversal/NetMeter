import CoreWLAN
import Darwin
import Foundation
import SystemConfiguration

struct NetworkSummary: Equatable, Sendable {
    var networkTitle: String      // 如 Wi-Fi SSID / "Wi-Fi" / "以太网" / "未连接"
    var interfaceName: String     // 如 "en0"
    var localIP: String           // 如 "192.168.1.100"
    var isWiFi: Bool

    static let placeholder = NetworkSummary(
        networkTitle: "正在检测网络…",
        interfaceName: "en0",
        localIP: "—",
        isWiFi: false
    )
}

enum NetworkInfoReader {
    static func current() -> NetworkSummary {
        let addrs = activeIPv4Interfaces()
        let hwPorts = hardwarePortMap()

        // 优先找拥有非回环私有/公网 IPv4 地址的物理网卡（en0, en1...）
        let preferred = addrs.sorted { a, b in
            if a.name == "en0" { return true }
            if b.name == "en0" { return false }
            return a.name < b.name
        }.first

        guard let active = preferred else {
            return NetworkSummary(networkTitle: "未连接网络", interfaceName: "—", localIP: "—", isWiFi: false)
        }

        let portType = hwPorts[active.name] ?? ""
        let isWiFi = portType.localizedCaseInsensitiveContains("Wi-Fi")
            || portType.localizedCaseInsensitiveContains("AirPort")
            || CWWiFiClient.shared().interface(withName: active.name) != nil

        var title = "以太网"
        if isWiFi {
            if let ssid = CWWiFiClient.shared().interface(withName: active.name)?.ssid(), !ssid.isEmpty {
                title = ssid
            } else {
                title = "Wi-Fi"
            }
        } else if portType.localizedCaseInsensitiveContains("Thunderbolt") {
            title = "雷雳以太网"
        } else if active.name.hasPrefix("pdp_ip") {
            title = "蜂窝移动网络"
        }

        return NetworkSummary(
            networkTitle: title,
            interfaceName: active.name,
            localIP: active.ip,
            isWiFi: isWiFi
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
                        if !ip.hasPrefix("169.254.") {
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

    private static func hardwarePortMap() -> [String: String] {
        guard let list = SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] else { return [:] }
        var map: [String: String] = [:]
        for iface in list {
            if let bsd = SCNetworkInterfaceGetBSDName(iface) as String?,
               let type = SCNetworkInterfaceGetInterfaceType(iface) as String? {
                if type == (kSCNetworkInterfaceTypeIEEE80211 as String) {
                    map[bsd] = "Wi-Fi"
                } else if let disp = SCNetworkInterfaceGetLocalizedDisplayName(iface) as String? {
                    map[bsd] = disp
                } else {
                    map[bsd] = type
                }
            }
        }
        return map
    }
}
