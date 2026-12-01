import SwiftUI

/// A5 应用十大分类定义（内置自动识别 + 支持用户手动覆盖）
enum AppCategory: String, Codable, CaseIterable, Identifiable, Sendable {
    case cloudSync = "云同步与备份"
    case browser = "浏览器"
    case aiTool = "AI 工具"
    case communication = "通讯"
    case videoLive = "视频直播"
    case game = "游戏"
    case devTool = "开发工具"
    case systemService = "系统服务"
    case proxyVPN = "代理/VPN"
    case other = "其他"

    var id: String { rawValue }

    var symbol: String {
        switch self {
        case .cloudSync: return "icloud.and.arrow.up"
        case .browser: return "safari"
        case .aiTool: return "sparkles"
        case .communication: return "bubble.left.and.bubble.right"
        case .videoLive: return "play.tv"
        case .game: return "gamecontroller"
        case .devTool: return "hammer"
        case .systemService: return "gearshape.2"
        case .proxyVPN: return "network.badge.shield.half.filled"
        case .other: return "square.grid.2x2"
        }
    }

    var tint: Color {
        switch self {
        case .cloudSync: return DS.Colors.download
        case .browser: return DS.Colors.categoryBrowser
        case .aiTool: return DS.Colors.categoryAI
        case .communication: return DS.Colors.statusNormal
        case .videoLive: return DS.Colors.categoryVideo
        case .game: return DS.Colors.statusNotice
        case .devTool: return DS.Colors.upload
        case .systemService: return DS.Colors.unclassified
        case .proxyVPN: return DS.Colors.lan
        case .other: return Color.secondary
        }
    }
}

struct DSCategoryBadge: View {
    let category: AppCategory
    var fixedHorizontal: Bool = false

    var body: some View {
        HStack(spacing: 3.5) {
            Image(systemName: category.symbol)
                .font(.system(size: 8.5, weight: .semibold))
            Text(verbatim: category.rawValue)
                .font(.system(size: 10, weight: .medium))
                .lineLimit(1)
        }
        .foregroundStyle(category.tint)
        .padding(.horizontal, 6.5)
        .padding(.vertical, 2)
        .background(category.tint.opacity(0.12), in: Capsule())
        .overlay(Capsule().strokeBorder(category.tint.opacity(0.24), lineWidth: 0.8))
        .fixedSize(horizontal: fixedHorizontal, vertical: false)
    }
}

enum AppCategoryCatalog {
    static func classify(
        process: String,
        displayName: String,
        bundleId: String,
        overrides: [String: AppCategory] = [:]
    ) -> AppCategory {
        if !bundleId.isEmpty, let hit = overrides[bundleId] { return hit }
        if let hit = overrides[displayName] { return hit }
        if let hit = overrides[process] { return hit }

        let p = process.lowercased()
        let d = displayName.lowercased()
        let b = bundleId.lowercased()

        // 1. 代理 / VPN
        if ProxyDetector.isProxyCore(process) || ProxyDetector.isProxyControllerGUI(process)
            || p.contains("tailscale") || p.contains("wireguard") || p.contains("openvpn")
            || b.contains("clash") || b.contains("surge") || b.contains("tailscale") || b.contains("shadowrocket") {
            return .proxyVPN
        }

        // 2. AI 工具
        if p.hasPrefix("codex") || d.contains("chatgpt") || d.contains("claude") || d.contains("antigravity")
            || p == "agy" || d.contains("cursor") || p.contains("ollama") || p.contains("lm studio")
            || b.contains("openai") || b.contains("anthropic") || b.contains("antigravity") {
            return .aiTool
        }

        // 3. 浏览器
        if b.contains("chrome") || b.contains("safari") || b.contains("firefox") || b.contains("edgemac")
            || b.contains("company.thebrowser.browser") || b.contains("brave")
            || p.contains("webkit") || p.contains("safari") || p.contains("chrome") || p.contains("firefox") || d.contains("浏览器") {
            return .browser
        }

        // 4. 云同步与备份
        if p == "cloudd" || p == "bird" || p == "nsurlsessiond" || p == "photolibraryd" || p == "itunescloudd"
            || p.contains("onedrive") || p.contains("dropbox") || p.contains("baidunetdisk") || p.contains("aliyundrive")
            || p.contains("synology") || p.contains("timemachine") || p.contains("backupd")
            || d.contains("icloud") || d.contains("网盘") || d.contains("云同步") {
            return .cloudSync
        }

        // 5. 通讯与远程协助
        if b.contains("tencent.xinwechat") || b.contains("tencent.qq") || b.contains("telegram")
            || b.contains("discord") || b.contains("slack") || b.contains("lark") || b.contains("feishu") || b.contains("dingtalk")
            || p.contains("wechat") || p.contains("telegram") || p.contains("feishu") || p.contains("slack")
            || p.contains("uuremote") || d.contains("远程桌面") || d.contains("uu") {
            return .communication
        }

        // 6. 视频直播与媒体
        if p == "avconferenced" || p == "screensharingd" || p.contains("obs") || p.contains("bilibili")
            || p.contains("douyin") || p.contains("iina") || p.contains("vlc") || p.contains("zoom")
            || b.contains("zoom.us") || b.contains("bilibili") || d.contains("facetime") || d.contains("屏幕共享") {
            return .videoLive
        }

        // 7. 游戏
        if p.contains("steam") || b.contains("valvesoftware") || b.contains("epicgames") || b.contains("riotgames") || b.contains("blizzard") {
            return .game
        }

        // 8. 开发工具
        if p.contains("docker") || p == "node" || p.hasPrefix("python") || p == "git" || p.hasPrefix("git-")
            || p == "curl" || p.contains("ssh") || p.contains("xcode") || p.contains("go") || p.contains("cargo")
            || b.contains("docker") || b.contains("jetbrains") || b.contains("microsoft.vscode") || b.contains("iterm") {
            return .devTool
        }

        // 9. 系统服务与输入法
        if p == "kernel_task" || p == "mdnsresponder" || p == "rapportd" || p == "sharingd" || p == "netbiosd"
            || p == "apsd" || p == "trustd" || p == "softwareupdated" || p == "timed" || p == "helpd"
            || p == "syspolicyd" || p.hasPrefix("parsec") || p.hasPrefix("networkservice") || p == "mobileassetd"
            || p.hasPrefix("amp") || p == "akd" || p == "findmydeviced" || p == "appstoreagent"
            || p == "wetype" || d.contains("输入法") || b.hasPrefix("com.apple.") {
            return .systemService
        }

        return .other
    }
}
