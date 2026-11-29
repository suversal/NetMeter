import Foundation
import ServiceManagement

/// 登录时启动管理器：优先使用 SMAppService.mainApp，签名或目录受限时自动回退到 LaunchAgent plist（见 PRD 3.3⑤）
enum LoginItemManager {
    static let agentLabel = "com.local.netmeter"

    static var launchAgentURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(agentLabel).plist")
    }

    static var isEnabled: Bool {
        if SMAppService.mainApp.status == .enabled {
            return true
        }
        return FileManager.default.fileExists(atPath: launchAgentURL.path)
    }

    @discardableResult
    static func setEnabled(_ enabled: Bool) -> Bool {
        if enabled {
            do {
                try SMAppService.mainApp.register()
                if SMAppService.mainApp.status == .enabled {
                    try? FileManager.default.removeItem(at: launchAgentURL)
                    return true
                }
            } catch {
                // ad-hoc 签名或非 /Applications 路径下回退到 LaunchAgent plist
            }
            return installLaunchAgentPlist()
        } else {
            try? SMAppService.mainApp.unregister()
            if FileManager.default.fileExists(atPath: launchAgentURL.path) {
                try? FileManager.default.removeItem(at: launchAgentURL)
            }
            return true
        }
    }

    private static func installLaunchAgentPlist() -> Bool {
        guard let exe = Bundle.main.executablePath else { return false }
        let plist: [String: Any] = [
            "Label": agentLabel,
            "ProgramArguments": [exe],
            "RunAtLoad": true,
            "KeepAlive": ["SuccessfulExit": false],
            "ProcessType": "Interactive",
        ]
        do {
            let dir = launchAgentURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try data.write(to: launchAgentURL, options: .atomic)
            return true
        } catch {
            return false
        }
    }
}
