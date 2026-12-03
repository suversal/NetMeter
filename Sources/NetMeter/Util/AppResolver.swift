import AppKit
import Darwin
import Foundation

struct ResolvedProcessInfo: Sendable {
    let rawName: String
    let displayName: String
    let bundleId: String
    let path: String
}

enum ProxyDetector {
    static let proxyCoreNames: Set<String> = [
        "verge-mihomo", "mihomo", "clash", "clash-meta", "ClashX", "ClashX Pro", "ClashX Meta",
        "sing-box", "xray", "v2ray", "surge", "Surge", "Surge-Mac", "SurgeMac", "com.nssurge.surge-mac.ne",
        "Stash", "stash", "Karing", "karing", "Loon", "loon", "Shadowrocket", "shadowrocket",
        "ss-local", "shadowsocks", "trojan", "hysteria", "tuic", "naive", "privoxy"
    ]

    static let proxyGUIControllerNames: Set<String> = [
        "clash-verge", "Clash Verge", "Clash Nyanpasu", "FlClash"
    ]

    static let defaultProxyPorts: Set<String> = [
        "7890", "7891", "7892", "7893", "7895", "7897", "7898", "7899",
        "1080", "1086", "1087", "10808", "10809", "6152", "6153", "8118"
    ]

    static func isProxyCore(_ rawName: String) -> Bool {
        if proxyCoreNames.contains(rawName) { return true }
        if isProxyControllerGUI(rawName) { return false }
        let lower = rawName.lowercased()
        return lower.contains("mihomo")
            || lower == "clash"
            || lower.hasPrefix("clash-")
            || lower.hasPrefix("clashx")
            || lower == "sing-box"
            || lower == "xray"
            || lower == "v2ray"
            || lower == "surge"
            || lower.hasPrefix("surge-")
            || lower.contains("surge-mac")
            || lower == "stash"
            || lower == "karing"
            || lower == "loon"
            || lower == "shadowrocket"
            || lower == "hysteria"
            || lower == "tuic"
            || lower == "trojan"
    }

    static func isProxyControllerGUI(_ rawName: String) -> Bool {
        if proxyGUIControllerNames.contains(rawName) { return true }
        let lower = rawName.lowercased()
        return lower == "clash-verge" || lower == "clash verge" || lower == "clash nyanpasu" || lower == "flclash"
    }
}

/// 进程友好名称与 App 图标解析器（带内存缓存，后台线程可安全调用元数据解析，图标在主线程读取/缓存）
final class AppResolver: @unchecked Sendable {
    static let shared = AppResolver()

    private let lock = NSLock()
    private var pidCache: [Int32: (ts: TimeInterval, info: ResolvedProcessInfo)] = [:]
    private var nameCache: [String: ResolvedProcessInfo] = [:]
    private var displayCache: [String: String] = [:]
    private var rawNameIconCache: [String: NSImage] = [:]
    private var cachedRunningBundlesAt: TimeInterval = 0
    private var cachedRunningBundles: [(exeLower: String, locLower: String, bundlePath: String)] = []
    private let iconCache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.countLimit = 1024
        return c
    }()

    /// 系统/常见后台进程的精炼友好中文名称映射表（杜绝「代理（Clash）（代理自身）」连环双括号）
    static let friendlyNames: [String: String] = [
        "kernel_task": "macOS 内核",
        "avconferenced": "屏幕共享 / FaceTime",
        "screensharingd": "屏幕共享服务",
        "verge-mihomo": "Clash / Mihomo",
        "mihomo": "Clash / Mihomo",
        "clash": "Clash",
        "clash-meta": "Clash Meta",
        "clash-verge": "Clash Verge",
        "sing-box": "sing-box",
        "xray": "Xray",
        "v2ray": "V2Ray",
        "surge": "Surge",
        "__proxy_direct__": "代理规则与测速",
        "mDNSResponder": "Bonjour 服务发现",
        "rapportd": "接力与隔空投送",
        "sharingd": "隔空投送与共享",
        "netbiosd": "NetBIOS 网络发现",
        "apsd": "Apple 推送服务",
        "nsurlsessiond": "iCloud 后台传输",
        "cloudd": "iCloud 云同步",
        "bird": "iCloud Drive 同步",
        "photolibraryd": "iCloud 照片同步",
        "trustd": "系统证书验证",
        "softwareupdated": "macOS 软件更新",
        "com.apple.WebKit.Networking": "Safari 网络引擎",
        "com.apple.WebKit": "Safari 网络引擎",
        "com.docker.backend": "Docker Desktop",
        "com.docker.back": "Docker Desktop",
        "WeType": "微信输入法",
        "UURemoteServer": "UU 远程桌面",
        "UU远程": "UU 远程桌面",
        "Tailscaled": "Tailscale",
        "tailscaled": "Tailscale",
        "agy": "Antigravity",
        "com.apple.Safari": "Safari",
        "com.apple.Safar": "Safari",
        "networkserviceproxy": "iCloud 专用代理",
        "networkservicep": "iCloud 专用代理",
        "mobileassetd": "系统资源更新",
        "itunescloudd": "Apple 媒体同步",
        "timed": "系统时间同步",
        "helpd": "macOS 帮助服务",
        "syspolicyd": "系统安全策略",
        "parsec-fbf": "聚焦搜索建议",
        "parsecd": "聚焦搜索建议",
        "sshd": "SSH 远程服务",
        "ssh": "SSH 客户端",
        "curl": "curl",
        "git-remote-https": "Git",
        "node": "Node.js",
        "Python": "Python",
        "python3": "Python",
    ]

    private init() {}

    /// 从 nettop 的 "Google Chrome H.1234" 提取 (rawName, pid)
    static func splitNettopProcess(_ procToken: String) -> (rawName: String, pid: Int32?) {
        if let dot = procToken.lastIndex(of: "."),
           let pidVal = Int32(procToken[procToken.index(after: dot)...]) {
            return (String(procToken[..<dot]), pidVal)
        }
        return (procToken, nil)
    }

    func resolve(rawName: String, pid: Int32?) -> ResolvedProcessInfo {
        let now = Date().timeIntervalSince1970
        if let pid, pid > 0 {
            lock.lock()
            if let hit = pidCache[pid], now - hit.ts < 120, hit.info.rawName == rawName {
                lock.unlock()
                return hit.info
            }
            lock.unlock()

            let resolved = resolveUncached(rawName: rawName, pid: pid)
            lock.lock()
            pidCache[pid] = (now, resolved)
            if pidCache.count > 1024 {
                pidCache = pidCache.filter { now - $0.value.ts < 300 }
                if pidCache.count > 900 {
                    let sortedKeys = pidCache.sorted { $0.value.ts < $1.value.ts }.prefix(pidCache.count - 768).map(\.key)
                    for k in sortedKeys { pidCache.removeValue(forKey: k) }
                }
            }
            if !resolved.path.isEmpty || !resolved.bundleId.isEmpty {
                if nameCache.count > 1024 {
                    nameCache.removeAll(keepingCapacity: true)
                }
                nameCache[rawName] = resolved
            }
            lock.unlock()
            return resolved
        }

        lock.lock()
        if let cached = nameCache[rawName] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let fallback = ResolvedProcessInfo(
            rawName: rawName,
            displayName: Self.friendlyDisplayName(rawName: rawName, bundleName: nil),
            bundleId: "",
            path: ""
        )
        return fallback
    }

    func displayName(for rawName: String, bundleId: String = "", path: String = "") -> String {
        if let mapped = Self.friendlyNames[rawName] {
            return mapped
        }
        let dKey = "\(rawName)|\(bundleId)|\(path)"
        lock.lock()
        if let hit = displayCache[dKey] {
            lock.unlock()
            return hit
        }
        if let cached = nameCache[rawName], cached.displayName != rawName {
            displayCache[dKey] = cached.displayName
            lock.unlock()
            return cached.displayName
        }
        lock.unlock()

        func storeAndReturn(_ result: String, cacheInNameMap: Bool = false) -> String {
            lock.lock()
            if displayCache.count > 2048 {
                displayCache.removeAll(keepingCapacity: true)
            }
            displayCache[dKey] = result
            if cacheInNameMap && result != rawName && nameCache[rawName] == nil {
                if nameCache.count > 1024 {
                    nameCache.removeAll(keepingCapacity: true)
                }
                nameCache[rawName] = ResolvedProcessInfo(rawName: rawName, displayName: result, bundleId: bundleId, path: path)
            }
            lock.unlock()
            return result
        }

        if !path.isEmpty, let appURL = Self.outermostAppBundleURL(fromPath: path) {
            if Thread.isMainThread {
                // 主线程快速提取 .app 文件名避免同步磁盘读取 Info.plist 阻塞 UI，后台异步预热本地化显示名
                let quickName = Self.friendlyDisplayName(rawName: rawName, bundleName: appURL.deletingPathExtension().lastPathComponent)
                DispatchQueue.global(qos: .utility).async { [weak self] in
                    guard let self, let bundle = Bundle(url: appURL) else { return }
                    let bName = (bundle.localizedInfoDictionary?["CFBundleDisplayName"] as? String)
                        ?? (bundle.localizedInfoDictionary?["CFBundleName"] as? String)
                        ?? (bundle.infoDictionary?["CFBundleDisplayName"] as? String)
                        ?? (bundle.infoDictionary?["CFBundleName"] as? String)
                        ?? appURL.deletingPathExtension().lastPathComponent
                    let full = Self.friendlyDisplayName(rawName: rawName, bundleName: bName)
                    self.lock.lock()
                    self.displayCache[dKey] = full
                    self.lock.unlock()
                }
                return storeAndReturn(quickName, cacheInNameMap: true)
            } else if let bundle = Bundle(url: appURL) {
                let bName = (bundle.localizedInfoDictionary?["CFBundleDisplayName"] as? String)
                    ?? (bundle.localizedInfoDictionary?["CFBundleName"] as? String)
                    ?? (bundle.infoDictionary?["CFBundleDisplayName"] as? String)
                    ?? (bundle.infoDictionary?["CFBundleName"] as? String)
                    ?? appURL.deletingPathExtension().lastPathComponent
                let name = Self.friendlyDisplayName(rawName: rawName, bundleName: bName)
                return storeAndReturn(name, cacheInNameMap: true)
            }
        }

        if !bundleId.isEmpty, !Thread.isMainThread,
           let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleId) {
            let name = Self.friendlyDisplayName(rawName: rawName, bundleName: appURL.deletingPathExtension().lastPathComponent)
            return storeAndReturn(name, cacheInNameMap: true)
        }

        return storeAndReturn(Self.friendlyDisplayName(rawName: rawName, bundleName: nil))
    }

    @MainActor private var fallbackGlyphIconCache: [String: NSImage] = [:]

    @MainActor
    func icon(rawName: String, bundleId: String = "", path: String = "") -> NSImage {
        let cacheKey = "\(rawName)|\(bundleId)|\(path)" as NSString
        if let cached = iconCache.object(forKey: cacheKey) {
            return cached
        }
        if let byName = rawNameIconCache[rawName] {
            iconCache.setObject(byName, forKey: cacheKey)
            return byName
        }
        lock.lock()
        let knownInfo = nameCache[rawName]
        lock.unlock()

        let effectivePath = !path.isEmpty ? path : (knownInfo?.path ?? "")
        let effectiveBundle = !bundleId.isEmpty ? bundleId : (knownInfo?.bundleId ?? "")

        // 纯命令行/系统守护进程（位于 /usr、/bin、/sbin 且不含 .app 包）直接走首字母徽标缓存，避免切页时对数十行逐一扫描 /Applications 造成 120Hz 掉帧
        let isPlainUnixBinary = !effectivePath.isEmpty
            && !effectivePath.contains(".app")
            && (effectivePath.hasPrefix("/usr/") || effectivePath.hasPrefix("/bin/") || effectivePath.hasPrefix("/sbin/") || effectivePath.hasPrefix("/opt/homebrew/"))

        var img: NSImage?
        if !isPlainUnixBinary {
            if !effectivePath.isEmpty,
               let appURL = Self.outermostAppBundleURL(fromPath: effectivePath),
               FileManager.default.isReadableFile(atPath: appURL.appendingPathComponent("Contents/Info.plist").path) {
                img = NSWorkspace.shared.icon(forFile: appURL.path)
            }

            if img == nil, !effectiveBundle.isEmpty,
               let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: effectiveBundle),
               FileManager.default.isReadableFile(atPath: appURL.appendingPathComponent("Contents/Info.plist").path) {
                img = NSWorkspace.shared.icon(forFile: appURL.path)
            }

            if img == nil {
                let now = Date().timeIntervalSince1970
                if now - cachedRunningBundlesAt > 30 || cachedRunningBundles.isEmpty {
                    cachedRunningBundlesAt = now
                    cachedRunningBundles = NSWorkspace.shared.runningApplications.compactMap { app in
                        guard let rawBundleURL = app.bundleURL,
                              let outerURL = Self.outermostAppBundleURL(fromPath: rawBundleURL.path) ?? (rawBundleURL.pathExtension == "app" ? rawBundleURL : nil) else {
                            return nil
                        }
                        let exeLower = app.executableURL?.lastPathComponent.lowercased() ?? ""
                        let locLower = app.localizedName?.lowercased() ?? ""
                        return (exeLower, locLower, outerURL.path)
                    }
                }
                let rawLower = rawName.lowercased()
                let dispLower = Self.friendlyDisplayName(rawName: rawName, bundleName: nil).lowercased()
                for entry in cachedRunningBundles {
                    let matched = (!entry.exeLower.isEmpty && (entry.exeLower == rawLower || entry.exeLower.hasPrefix(rawLower) || rawLower.hasPrefix(entry.exeLower)))
                        || (!entry.locLower.isEmpty && entry.locLower == dispLower)
                    if matched, FileManager.default.isReadableFile(atPath: entry.bundlePath + "/Contents/Info.plist") {
                        img = NSWorkspace.shared.icon(forFile: entry.bundlePath)
                        break
                    }
                }
            }

            if img == nil, effectiveBundle.isEmpty {
                let disp = Self.friendlyDisplayName(rawName: rawName, bundleName: nil)
                let candidatePaths = [
                    "/Applications/\(rawName).app",
                    "/Applications/\(disp).app",
                    "/Applications/Codex.app",
                    "/Applications/ChatGPT.app",
                    "/Library/Input Methods/\(rawName).app",
                    NSHomeDirectory() + "/Library/Input Methods/\(rawName).app",
                ]
                for cand in candidatePaths {
                    let candName = (cand as NSString).deletingPathExtension.components(separatedBy: "/").last?.lowercased() ?? ""
                    if candName == rawName.lowercased() || candName == disp.lowercased() || (rawName.lowercased().hasPrefix("codex") && (candName == "codex" || candName == "chatgpt")),
                       FileManager.default.isReadableFile(atPath: cand + "/Contents/Info.plist") {
                        img = NSWorkspace.shared.icon(forFile: cand)
                        break
                    }
                }
            }
        }

        let resolvedIcon: NSImage
        if let found = img, let verified = Self.rasterizeIfVisible(found) {
            resolvedIcon = verified
        } else {
            let glyphKey = String(rawName.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1)).uppercased()
            if let cachedGlyph = fallbackGlyphIconCache[glyphKey] {
                resolvedIcon = cachedGlyph
            } else {
                let rendered = Self.renderFallbackBadgeIcon(rawName: rawName)
                rendered.size = NSSize(width: 32, height: 32)
                fallbackGlyphIconCache[glyphKey] = rendered
                resolvedIcon = rendered
            }
        }
        resolvedIcon.size = NSSize(width: 32, height: 32)

        iconCache.setObject(resolvedIcon, forKey: cacheKey)
        if rawNameIconCache.count > 512 {
            rawNameIconCache.removeAll(keepingCapacity: true)
        }
        rawNameIconCache[rawName] = resolvedIcon
        return resolvedIcon
    }

    /// F3: 将获取到的系统图标光栅化并检查非透明像素占比；若因沙箱/Assets.car/缺失图标导致全透明空白，立即回退到精致通用图标，绝不留空白方块
    private static func rasterizeIfVisible(_ source: NSImage) -> NSImage? {
        let px = 64
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: px,
            pixelsHigh: px,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: px * 4,
            bitsPerPixel: 32
        ), let ptr = rep.bitmapData else { return nil }

        NSGraphicsContext.saveGraphicsState()
        if let ctx = NSGraphicsContext(bitmapImageRep: rep) {
            NSGraphicsContext.current = ctx
            ctx.imageInterpolation = .high
            source.draw(in: NSRect(x: 0, y: 0, width: px, height: px), from: .zero, operation: .sourceOver, fraction: 1.0)
        }
        NSGraphicsContext.restoreGraphicsState()

        var visiblePixels = 0
        var nonBlackPixels = 0
        let totalPixels = px * px
        let sampleStride = 8
        let sampledCount = totalPixels / sampleStride
        for i in stride(from: 0, to: totalPixels, by: sampleStride) {
            let r = Int(ptr[i * 4])
            let g = Int(ptr[i * 4 + 1])
            let b = Int(ptr[i * 4 + 2])
            let alpha = Int(ptr[i * 4 + 3])
            if alpha > 24 {
                visiblePixels += 1
                if (r + g + b) > 40 {
                    nonBlackPixels += 1
                }
            }
        }
        // 至少 5% 采样像素可见且至少 2.5% 非纯黑（排除 IconServices 失败时绘制的全黑方块）
        guard visiblePixels > (sampledCount / 20), nonBlackPixels > (sampledCount / 40) else { return nil }

        rep.size = NSSize(width: 32, height: 32)
        let out = NSImage(size: NSSize(width: 32, height: 32))
        out.addRepresentation(rep)
        return out
    }

    @MainActor
    private static var fallbackBadgeCache: [String: NSImage] = [:]

    @MainActor
    private static func renderFallbackBadgeIcon(rawName: String) -> NSImage {
        let bucketKey: String
        let symbolName: String
        let topColor: NSColor
        let bottomColor: NSColor

        let lower = rawName.lowercased()
        if rawName == "kernel_task" {
            bucketKey = "cpu"
            symbolName = "cpu.fill"
            topColor = NSColor(calibratedRed: 0.36, green: 0.42, blue: 0.55, alpha: 1.0)
            bottomColor = NSColor(calibratedRed: 0.20, green: 0.25, blue: 0.36, alpha: 1.0)
        } else if lower.contains("mihomo") || lower.contains("clash") || lower.contains("sing-box") || lower.contains("xray") {
            bucketKey = "proxy"
            symbolName = "globe.asia.australia.fill"
            topColor = NSColor(calibratedRed: 0.16, green: 0.56, blue: 0.98, alpha: 1.0)
            bottomColor = NSColor(calibratedRed: 0.08, green: 0.34, blue: 0.78, alpha: 1.0)
        } else if lower == "agy" || lower.contains("antigravity") || lower.hasPrefix("codex") || lower.contains("claude") {
            bucketKey = "ai"
            symbolName = "sparkles"
            topColor = NSColor(calibratedRed: 0.62, green: 0.40, blue: 0.98, alpha: 1.0)
            bottomColor = NSColor(calibratedRed: 0.38, green: 0.20, blue: 0.82, alpha: 1.0)
        } else if lower == "curl" || lower.hasPrefix("git") || lower.contains("ssh") {
            bucketKey = "cli"
            symbolName = "terminal.fill"
            topColor = NSColor(calibratedRed: 0.98, green: 0.56, blue: 0.14, alpha: 1.0)
            bottomColor = NSColor(calibratedRed: 0.84, green: 0.34, blue: 0.04, alpha: 1.0)
        } else if lower == "node" || lower.hasPrefix("python") || lower == "go" || lower == "cargo" {
            bucketKey = "dev"
            symbolName = "chevron.left.forwardslash.chevron.right"
            topColor = NSColor(calibratedRed: 0.20, green: 0.76, blue: 0.48, alpha: 1.0)
            bottomColor = NSColor(calibratedRed: 0.10, green: 0.52, blue: 0.32, alpha: 1.0)
        } else if lower == "cloudd" || lower == "bird" || lower == "nsurlsessiond" || lower == "photolibraryd" {
            bucketKey = "icloud"
            symbolName = "icloud.fill"
            topColor = NSColor(calibratedRed: 0.22, green: 0.68, blue: 0.98, alpha: 1.0)
            bottomColor = NSColor(calibratedRed: 0.08, green: 0.44, blue: 0.88, alpha: 1.0)
        } else if lower.contains("avconference") || lower.contains("screensharing") || lower.contains("remote") {
            bucketKey = "remote"
            symbolName = "display"
            topColor = NSColor(calibratedRed: 0.54, green: 0.44, blue: 0.92, alpha: 1.0)
            bottomColor = NSColor(calibratedRed: 0.36, green: 0.28, blue: 0.72, alpha: 1.0)
        } else if lower.contains("docker") {
            bucketKey = "docker"
            symbolName = "shippingbox.fill"
            topColor = NSColor(calibratedRed: 0.12, green: 0.62, blue: 0.94, alpha: 1.0)
            bottomColor = NSColor(calibratedRed: 0.05, green: 0.42, blue: 0.76, alpha: 1.0)
        } else {
            bucketKey = "generic"
            symbolName = "app.connected.to.app.below.fill"
            topColor = NSColor(calibratedRed: 0.42, green: 0.48, blue: 0.58, alpha: 1.0)
            bottomColor = NSColor(calibratedRed: 0.26, green: 0.31, blue: 0.40, alpha: 1.0)
        }

        if let cached = fallbackBadgeCache[bucketKey] {
            return cached
        }

        let px = 64
        let ptSize = NSSize(width: 32, height: 32)
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: px,
            pixelsHigh: px,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: px * 4,
            bitsPerPixel: 32
        ) else {
            return NSImage(size: ptSize)
        }
        rep.size = ptSize

        NSGraphicsContext.saveGraphicsState()
        if let ctx = NSGraphicsContext(bitmapImageRep: rep) {
            NSGraphicsContext.current = ctx
            ctx.imageInterpolation = .high
            let rect = NSRect(origin: .zero, size: ptSize)
            let inset = rect.insetBy(dx: 2, dy: 2)
            let path = NSBezierPath(roundedRect: inset, xRadius: 7, yRadius: 7)
            if let grad = NSGradient(starting: topColor, ending: bottomColor) {
                grad.draw(in: path, angle: -90)
            } else {
                topColor.setFill()
                path.fill()
            }
            let cfg = NSImage.SymbolConfiguration(pointSize: 14, weight: .semibold)
                .applying(.init(paletteColors: [.white]))
            if let sym = NSImage(systemSymbolName: symbolName, accessibilityDescription: bucketKey)?
                .withSymbolConfiguration(cfg) {
                let symRect = NSRect(
                    x: (rect.width - sym.size.width) / 2,
                    y: (rect.height - sym.size.height) / 2,
                    width: sym.size.width,
                    height: sym.size.height
                )
                sym.draw(in: symRect, from: .zero, operation: .sourceOver, fraction: 1.0)
            }
        }
        NSGraphicsContext.restoreGraphicsState()

        let image = NSImage(size: ptSize)
        image.addRepresentation(rep)
        image.isTemplate = false
        fallbackBadgeCache[bucketKey] = image
        return image
    }

    private func resolveUncached(rawName: String, pid: Int32) -> ResolvedProcessInfo {
        var exePath = ""
        var buf = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let len = proc_pidpath(pid, &buf, UInt32(buf.count))
        if len > 0 {
            exePath = String(cString: buf)
        }

        var bundleId = ""
        var bundleDisplayName: String? = nil
        var bestPath = exePath

        if let running = NSRunningApplication(processIdentifier: pid) {
            if let bid = running.bundleIdentifier {
                bundleId = bid
            }
            if let locName = running.localizedName, !locName.isEmpty {
                bundleDisplayName = locName
            }
            if let bURL = running.bundleURL {
                bestPath = bURL.path
            }
        }

        if !exePath.isEmpty, let appURL = Self.outermostAppBundleURL(fromPath: exePath) {
            bestPath = appURL.path
            if let bundle = Bundle(url: appURL) {
                if bundleId.isEmpty, let bid = bundle.bundleIdentifier {
                    bundleId = bid
                }
                if bundleDisplayName == nil {
                    bundleDisplayName = (bundle.localizedInfoDictionary?["CFBundleDisplayName"] as? String)
                        ?? (bundle.localizedInfoDictionary?["CFBundleName"] as? String)
                        ?? (bundle.infoDictionary?["CFBundleDisplayName"] as? String)
                        ?? (bundle.infoDictionary?["CFBundleName"] as? String)
                        ?? appURL.deletingPathExtension().lastPathComponent
                }
            }
        }

        let display = Self.friendlyDisplayName(rawName: rawName, bundleName: bundleDisplayName)
        return ResolvedProcessInfo(rawName: rawName, displayName: display, bundleId: bundleId, path: bestPath)
    }

    static func friendlyDisplayName(rawName: String, bundleName: String?) -> String {
        // 优先匹配明确的系统/代理核心映射表（如 verge-mihomo 在 Clash Verge 内时明确标出代理核心）
        if let mapped = friendlyNames[rawName] {
            return mapped
        }
        if let bName = bundleName, !bName.isEmpty {
            if let bundleAlias = friendlyNames[bName] {
                return bundleAlias
            }
            return bName
        }
        // 处理常见浏览器/Electron/AI 助手 Helper 多进程与截断名合并
        if rawName.hasPrefix("Google Chrome") { return "Google Chrome" }
        if rawName.hasPrefix("Microsoft Edge") { return "Microsoft Edge" }
        if rawName.lowercased().hasPrefix("codex") { return "ChatGPT" }
        return rawName
    }

    /// 向上查找最外层的 .app Bundle（使浏览器/Electron 的 Helper 子进程归属到主应用图标与名称）
    static func outermostAppBundleURL(fromPath path: String) -> URL? {
        let components = (path as NSString).pathComponents
        var outermostIndex: Int? = nil
        for (idx, comp) in components.enumerated() {
            if comp.hasSuffix(".app") {
                outermostIndex = idx
                break
            }
        }
        guard let idx = outermostIndex else { return nil }
        let prefixComponents = Array(components[0...idx])
        let appPath = NSString.path(withComponents: prefixComponents)
        return URL(fileURLWithPath: appPath)
    }
}
