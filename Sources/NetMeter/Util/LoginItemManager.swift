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
        let status = SMAppService.mainApp.status
        if status == .enabled || status == .requiresApproval {
            return true
        }
        return FileManager.default.fileExists(atPath: launchAgentURL.path)
    }

    static var requiresSystemApproval: Bool {
        SMAppService.mainApp.status == .requiresApproval
    }

    @discardableResult
    static func setEnabled(_ enabled: Bool) -> Bool {
        if enabled {
            do {
                try SMAppService.mainApp.register()
                let st = SMAppService.mainApp.status
                if st == .enabled || st == .requiresApproval {
                    // SMAppService 已生效或等待系统设置批准时，移除旧 LaunchAgent plist 避免批准后产生双重自启
                    try? FileManager.default.removeItem(at: launchAgentURL)
                    return true
                }
            } catch {
                let st = SMAppService.mainApp.status
                if st == .enabled || st == .requiresApproval {
                    try? FileManager.default.removeItem(at: launchAgentURL)
                    return true
                }
                // ad-hoc 签名或非标准目录受限时回退到 LaunchAgent plist
            }
            return installLaunchAgentPlist()
        } else {
            var ok = true
            let st = SMAppService.mainApp.status
            if st == .enabled || st == .requiresApproval {
                do {
                    try SMAppService.mainApp.unregister()
                } catch {
                    ok = false
                }
            }
            if FileManager.default.fileExists(atPath: launchAgentURL.path) {
                do {
                    try FileManager.default.removeItem(at: launchAgentURL)
                } catch {
                    ok = false
                }
            }
            return ok
        }
    }

    private static func installLaunchAgentPlist() -> Bool {
        let bundleURL = Bundle.main.bundleURL.standardizedFileURL
        let bundlePath = bundleURL.path
        let isSafeBundleLocation = !bundlePath.hasPrefix("/tmp/")
            && !bundlePath.hasPrefix("/private/tmp/")
            && !bundlePath.contains("/build/")
        let preferredInstalledExe = "/Applications/NetMeter.app/Contents/MacOS/NetMeter"

        let exe: String
        if bundleURL.pathExtension == "app",
           isSafeBundleLocation,
           let curExe = Bundle.main.executablePath,
           FileManager.default.isExecutableFile(atPath: curExe) {
            exe = curExe
        } else if FileManager.default.isExecutableFile(atPath: preferredInstalledExe) {
            exe = preferredInstalledExe
        } else if let curExe = Bundle.main.executablePath,
                  !curExe.hasPrefix("/tmp/"),
                  !curExe.hasPrefix("/private/tmp/"),
                  !curExe.contains("/build/"),
                  FileManager.default.isExecutableFile(atPath: curExe) {
            exe = curExe
        } else {
            return false
        }
        // 仅在用户登录时后台静默启动一次（传入 --launched-at-login 防止冷启动抢占焦点），不设置 KeepAlive 强制拉起
        let plist: [String: Any] = [
            "Label": agentLabel,
            "ProgramArguments": [exe, "--launched-at-login"],
            "RunAtLoad": true,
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
