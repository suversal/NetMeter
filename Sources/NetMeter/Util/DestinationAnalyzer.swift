import Darwin
import SwiftUI

struct KnownServiceInfo: Equatable, Sendable {
    let name: String
    let color: Color
    let symbol: String
}

struct DSServiceBadge: View {
    let name: String
    var isProxiedNode: Bool = false
    var fixedHorizontal: Bool = false

    var body: some View {
        if isProxiedNode {
            HStack(spacing: 3.5) {
                Image(systemName: "arrow.triangle.branch")
                    .font(.system(size: 8.5, weight: .semibold))
                Text("代理中转")
                    .font(.system(size: 10, weight: .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(DS.Colors.lan)
            .padding(.horizontal, 6.5)
            .padding(.vertical, 2)
            .background(DS.Colors.lan.opacity(0.12), in: Capsule())
            .overlay(Capsule().strokeBorder(DS.Colors.lan.opacity(0.24), lineWidth: 0.8))
            .fixedSize(horizontal: fixedHorizontal, vertical: false)
        } else if !name.isEmpty {
            let info = DestinationAnalyzer.serviceInfo(forServiceName: name)
            HStack(spacing: 3.5) {
                Image(systemName: info.symbol)
                    .font(.system(size: 8.5, weight: .semibold))
                Text(verbatim: name)
                    .font(.system(size: 10, weight: .semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(info.color)
            .padding(.horizontal, 6.5)
            .padding(.vertical, 2)
            .background(info.color.opacity(0.12), in: Capsule())
            .overlay(Capsule().strokeBorder(info.color.opacity(0.24), lineWidth: 0.8))
            .fixedSize(horizontal: fixedHorizontal, vertical: false)
        }
    }
}

/// A4 公网去向聚合与常见云/AI/互联网服务识别表
enum DestinationAnalyzer {
    /// 剥离入库键中附带的冗余「 (代理节点)」后缀，供界面清爽展示域名/网段（配合代理徽章呈现，不再重复挤占列宽）
    static func cleanDisplayKey(_ destKey: String) -> String {
        if destKey.hasSuffix(" (代理节点)") {
            return String(destKey.dropLast(" (代理节点)".count))
        }
        if destKey.hasSuffix("(代理节点)") {
            return String(destKey.dropLast("(代理节点)".count))
        }
        return destKey
    }
    private static let multiPartSuffixes: Set<String> = [
        "com.cn", "net.cn", "org.cn", "gov.cn", "edu.cn", "com.hk", "co.uk", "co.jp", "co.kr", "com.tw"
    ]

    /// 将 PTR / SNI 主机名或公网 IP 规约为注册根域名（如 p12.icloud.com -> icloud.com）或 /24、/48 网段
    static func normalizeDestination(remoteIP: String, ptrHost: String?) -> (destKey: String, serviceName: String) {
        if let host = ptrHost?.trimmingCharacters(in: CharacterSet(charactersIn: ". \t\n")).lowercased(),
           !host.isEmpty, host.contains("."), !isNumericIPv4(host) {
            let regDomain = extractRegistrableDomain(host)
            let svc = matchService(domain: regDomain, fullHost: host, ip: remoteIP)
            return (regDomain, svc)
        }
        if LANClassifier.isFakeIP(remoteIP) {
            return ("网关透明代理 (Fake-IP)", "代理网关")
        }

        let ipSvc = matchServiceByIP(remoteIP)
        let subnet = aggregateSubnet(remoteIP)
        return (subnet, ipSvc)
    }

    static func extractRegistrableDomain(_ host: String) -> String {
        let labels = host.split(separator: ".").map(String.init)
        guard labels.count >= 2 else { return host }
        let lastTwo = "\(labels[labels.count - 2]).\(labels[labels.count - 1])"
        if multiPartSuffixes.contains(lastTwo), labels.count >= 3 {
            return "\(labels[labels.count - 3]).\(lastTwo)"
        }
        return lastTwo
    }

    static func aggregateSubnet(_ ip: String) -> String {
        let trimmed = ip.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.contains(":") {
            let cleanV6 = trimmed.split(separator: "%", maxSplits: 1).first.map(String.init) ?? trimmed
            var addr6 = in6_addr()
            if inet_pton(AF_INET6, cleanV6, &addr6) == 1 {
                var bytes = withUnsafeBytes(of: &addr6) { Array($0) }
                // ::ffff:0:0/96 映射地址按嵌入的 IPv4 /24 聚合
                if bytes[0..<10].allSatisfy({ $0 == 0 }) && bytes[10] == 0xFF && bytes[11] == 0xFF {
                    return "\(bytes[12]).\(bytes[13]).\(bytes[14]).0/24"
                }
                for i in 6..<16 { bytes[i] = 0 }
                var masked = in6_addr()
                withUnsafeMutableBytes(of: &masked) { dst in
                    for i in 0..<16 { dst[i] = bytes[i] }
                }
                var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
                inet_ntop(AF_INET6, &masked, &buf, socklen_t(INET6_ADDRSTRLEN))
                return "\(String(cString: buf).lowercased())/48"
            }
            return trimmed
        } else {
            var addr4 = in_addr()
            if inet_pton(AF_INET, trimmed, &addr4) == 1 {
                let bytes = withUnsafeBytes(of: &addr4) { Array($0) }
                return "\(bytes[0]).\(bytes[1]).\(bytes[2]).0/24"
            }
            let octets = trimmed.split(separator: ".")
            if octets.count == 4 {
                return "\(octets[0]).\(octets[1]).\(octets[2]).0/24"
            }
            return trimmed
        }
    }

    private static func isNumericIPv4(_ s: String) -> Bool {
        let parts = s.split(separator: ".")
        return parts.count == 4 && parts.allSatisfy { Int($0) != nil }
    }

    static func matchService(domain: String, fullHost: String, ip: String) -> String {
        let d = domain.lowercased()
        let h = fullHost.lowercased()

        if d == "icloud.com" || d == "icloud-content.com" || d == "me.com" || h.contains("icloud") {
            return "iCloud"
        }
        if d == "apple.com" || d == "cdn-apple.com" || d == "mzstatic.com" || d == "aaplimg.com" || h.contains("swcdn") || h.contains("appldnld") {
            return h.contains("swcdn") || h.contains("appldnld") ? "Apple 更新" : "Apple 服务"
        }
        if h.contains("drive.google") || h.contains("docs.google") {
            return "Google Drive"
        }
        if h.contains("generativelanguage") || h.contains("gemini") || d == "ai.google" {
            return "Google AI"
        }
        if d == "google.com" || d == "googleapis.com" || d == "1e100.net" || d == "gstatic.com" || d == "gvt1.com" || d == "googlevideo.com" {
            return "Google"
        }
        if d == "onedrive.com" || d == "1drv.ms" || d == "sharepoint.com" || h.contains("onedrive") {
            return "OneDrive"
        }
        if d == "microsoft.com" || d == "live.com" || d == "office.com" || d == "azure.com" || d == "windows.net" || d == "msftconnecttest.com" {
            return "Microsoft"
        }
        if d == "dropbox.com" || d == "dropboxapi.com" || d == "dropboxstatic.com" {
            return "Dropbox"
        }
        if d == "baidupcs.com" || h.contains("pan.baidu") || d == "baidu.com" || d == "bdstatic.com" || d == "bcebos.com" {
            return d == "baidupcs.com" || h.contains("pan.baidu") ? "百度网盘" : "百度"
        }
        if d == "aliyundrive.com" || d == "alipan.com" || h.contains("alipan") {
            return "阿里云盘"
        }
        if d == "aliyun.com" || d == "alicdn.com" || d == "aliyuncs.com" || d == "taobao.com" {
            return "阿里云"
        }
        if d == "qq.com" || d == "wechat.com" || d == "tenpay.com" || d == "myqcloud.com" || d == "gtimg.com" || d == "tencent.com" || d == "qpic.cn" {
            return "腾讯/微信"
        }
        if d == "douyin.com" || d == "bytedance.com" || d == "byteimg.com" || d == "snssdk.com" || d == "toutiao.com" || d == "feishu.cn" || d == "volces.com" {
            return "抖音/字节"
        }
        if d == "bilibili.com" || d == "bilivideo.com" || d == "hdslb.com" || d == "biliapi.net" {
            return "B 站"
        }
        if d == "steampowered.com" || d == "steamcommunity.com" || d == "steamserver.net" || d == "steamcontent.com" || d == "steamstatic.com" {
            return "Steam"
        }
        if d == "openai.com" || d == "chatgpt.com" || d == "oaistatic.com" || d == "oaiusercontent.com" {
            return "OpenAI"
        }
        if d == "anthropic.com" || d == "claude.ai" || d == "claudeusercontent.com" {
            return "Anthropic"
        }
        if d == "cursor.sh" || d == "cursor.com" {
            return "Cursor AI"
        }
        if d == "telegram.org" || d == "t.me" || d == "telesco.pe" || d == "tdesktop.com" {
            return "Telegram"
        }
        if d == "x.com" || d == "twitter.com" || d == "twimg.com" {
            return "X / Twitter"
        }
        if d == "youtube.com" || d == "ytimg.com" || d == "youtu.be" {
            return "YouTube"
        }
        if d == "github.com" || d == "githubusercontent.com" || d == "githubassets.com" {
            return "GitHub"
        }
        if d == "cloudflare.com" || d == "cloudflarenet.com" {
            return "Cloudflare"
        }
        if d == "amazonaws.com" || d == "cloudfront.net" {
            return "AWS"
        }
        if d == "akamaitechnologies.com" || d == "akadns.net" || d == "akamai.net" {
            return "Akamai CDN"
        }
        return matchServiceByIP(ip)
    }

    static func matchServiceByIP(_ ip: String) -> String {
        let lower = ip.lowercased()
        if lower.hasPrefix("17.") || lower.hasPrefix("2620:149:") { return "iCloud / Apple" }
        if lower.hasPrefix("223.5.5.") || lower.hasPrefix("223.6.6.") || lower.hasPrefix("2400:3200:") { return "阿里云" }
        if lower.hasPrefix("119.29.29.") || lower.hasPrefix("119.28.28.") || lower.hasPrefix("2402:4e00:") { return "腾讯/微信" }
        if lower.hasPrefix("8.8.8.") || lower.hasPrefix("8.8.4.") || lower.hasPrefix("142.250.") || lower.hasPrefix("172.217.") || lower.hasPrefix("2404:6800:") { return "Google" }
        if lower.hasPrefix("1.1.1.") || lower.hasPrefix("1.0.0.") || lower.hasPrefix("104.16.") || lower.hasPrefix("104.18.") || lower.hasPrefix("2606:4700:") { return "Cloudflare" }
        if lower.hasPrefix("140.82.11") { return "GitHub" }
        if lower.hasPrefix("180.76.76.") { return "百度" }
        return ""
    }

    static func serviceInfo(forServiceName name: String) -> KnownServiceInfo {
        switch name {
        case "iCloud", "iCloud / Apple", "Apple 更新", "Apple 服务":
            return KnownServiceInfo(name: name, color: DS.Colors.download, symbol: "icloud.fill")
        case "Google Drive", "Google":
            return KnownServiceInfo(name: name, color: DS.Colors.categoryBrowser, symbol: "globe")
        case "Google AI", "OpenAI", "Anthropic", "Cursor AI":
            return KnownServiceInfo(name: name, color: DS.Colors.categoryAI, symbol: "sparkles")
        case "Telegram", "X / Twitter":
            return KnownServiceInfo(name: name, color: DS.Colors.download, symbol: "paperplane.fill")
        case "YouTube":
            return KnownServiceInfo(name: name, color: DS.Colors.categoryVideo, symbol: "play.tv.fill")
        case "OneDrive", "Microsoft":
            return KnownServiceInfo(name: name, color: DS.Colors.serviceMicrosoft, symbol: "cloud.fill")
        case "Dropbox":
            return KnownServiceInfo(name: name, color: DS.Colors.downloadDeep, symbol: "shippingbox.fill")
        case "百度网盘", "百度":
            return KnownServiceInfo(name: name, color: DS.Colors.download, symbol: "externaldrive.fill.badge.icloud")
        case "阿里云盘", "阿里云":
            return KnownServiceInfo(name: name, color: DS.Colors.upload, symbol: "cloud.bolt.fill")
        case "腾讯/微信":
            return KnownServiceInfo(name: name, color: DS.Colors.statusNormal, symbol: "message.fill")
        case "抖音/字节":
            return KnownServiceInfo(name: name, color: DS.Colors.categoryVideo, symbol: "play.rectangle.fill")
        case "B 站":
            return KnownServiceInfo(name: name, color: DS.Colors.categoryVideo, symbol: "tv.fill")
        case "Steam":
            return KnownServiceInfo(name: name, color: DS.Colors.serviceSteam, symbol: "gamecontroller.fill")
        case "GitHub":
            return KnownServiceInfo(name: name, color: Color.primary.opacity(0.8), symbol: "chevron.left.forwardslash.chevron.right")
        default:
            return KnownServiceInfo(name: name, color: DS.Colors.download, symbol: "server.rack")
        }
    }
}
