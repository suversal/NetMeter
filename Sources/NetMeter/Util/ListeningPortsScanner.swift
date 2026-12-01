import AppKit
import Darwin
import Foundation

struct ListeningPortItem: Identifiable, Equatable, Sendable {
    var id: String { "\(pid):\(port)" }
    let pid: Int32
    let rawProcess: String
    let displayName: String
    let bundleId: String
    let path: String
    let port: Int
    var bindAddresses: [String]
    var isExposedToLAN: Bool
    let serviceHint: String

    var bindSummary: String {
        if isExposedToLAN {
            if bindAddresses.contains("*") || bindAddresses.contains("0.0.0.0") || bindAddresses.contains("[::]") {
                return "0.0.0.0（全部接口）"
            }
            return bindAddresses.joined(separator: ", ")
        }
        return "127.0.0.1（仅本机）"
    }

    var localBrowserURL: URL? {
        guard port > 0 && port <= 65535 else { return nil }
        let scheme = (port == 443 || port == 8443) ? "https" : "http"
        return URL(string: "\(scheme)://127.0.0.1:\(port)")
    }
}

/// 基于系统 `/usr/sbin/lsof -nP -iTCP -sTCP:LISTEN -F pcnPT` 的零依赖本机监听端口扫描与安全管理服务
enum ListeningPortsScanner {
    static func scanAsync(completion: @escaping @MainActor @Sendable ([ListeningPortItem]) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let items = scanSync()
            DispatchQueue.main.async {
                completion(items)
            }
        }
    }

    static func scanSync() -> [ListeningPortItem] {
        guard let out = SafeProcessRunner.run(
            executable: "/usr/sbin/lsof",
            arguments: ["-nP", "-iTCP", "-sTCP:LISTEN", "-F", "pcnPT"],
            timeout: 4.0
        ), !out.timedOut,
        let text = String(data: out.stdout, encoding: .utf8), !text.isEmpty else {
            return []
        }

        var curPID: Int32 = 0
        var curCmd: String = ""
        var merged: [String: ListeningPortItem] = [:]

        for rawLine in text.split(whereSeparator: \.isNewline) {
            guard let prefix = rawLine.first else { continue }
            let val = String(rawLine.dropFirst())

            switch prefix {
            case "p":
                curPID = Int32(val) ?? 0
            case "c":
                curCmd = val
            case "n":
                guard curPID > 0, let parsed = parseEndpoint(val) else { continue }
                let key = "\(curPID):\(parsed.port)"
                let exposed = !isLoopbackBind(parsed.host)
                if var existing = merged[key] {
                    if !existing.bindAddresses.contains(parsed.host) {
                        existing.bindAddresses.append(parsed.host)
                    }
                    if exposed { existing.isExposedToLAN = true }
                    merged[key] = existing
                } else {
                    let resolved = AppResolver.shared.resolve(rawName: curCmd, pid: curPID)
                    merged[key] = ListeningPortItem(
                        pid: curPID,
                        rawProcess: curCmd,
                        displayName: resolved.displayName,
                        bundleId: resolved.bundleId,
                        path: resolved.path,
                        port: parsed.port,
                        bindAddresses: [parsed.host],
                        isExposedToLAN: exposed,
                        serviceHint: portHint(port: parsed.port, process: curCmd)
                    )
                }
            default:
                break
            }
        }

        return merged.values.sorted { a, b in
            if a.isExposedToLAN != b.isExposedToLAN {
                return a.isExposedToLAN && !b.isExposedToLAN
            }
            if a.port != b.port { return a.port < b.port }
            return a.pid < b.pid
        }
    }

    /// 优雅终止或强制杀死目标进程（发送信号前校验 proc_pidpath 可执行路径/名称一致性，杜绝缓存延迟下 PID 复用误杀）
    @MainActor
    static func terminateProcess(pid: Int32, force: Bool, expectedNameOrPath: String? = nil) -> Bool {
        guard pid > 1 && pid != ProcessInfo.processInfo.processIdentifier else { return false }
        if let expected = expectedNameOrPath?.trimmingCharacters(in: .whitespacesAndNewlines), !expected.isEmpty {
            var pathBuf = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
            let ret = proc_pidpath(pid, &pathBuf, UInt32(pathBuf.count))
            if ret > 0 {
                let livePath = String(cString: pathBuf)
                let liveBase = URL(fileURLWithPath: livePath).lastPathComponent.lowercased()
                let expLower = expected.lowercased()
                let expBase = URL(fileURLWithPath: expected).lastPathComponent.lowercased()
                let matches = livePath.lowercased().contains(expLower)
                    || liveBase == expBase
                    || liveBase.hasPrefix(expLower)
                    || expLower.hasPrefix(liveBase)
                if !matches {
                    return false
                }
            }
        }
        if !force, let app = NSRunningApplication(processIdentifier: pid) {
            if app.terminate() { return true }
        }
        let sig = force ? SIGKILL : SIGTERM
        return Darwin.kill(pid, sig) == 0
    }

    private static func parseEndpoint(_ raw: String) -> (host: String, port: Int)? {
        // lsof 监听行形如 "*:3000"、"127.0.0.1:7897"、"[::1]:5173"、"[fe80::1%lo0]:49152"
        guard !raw.contains("->"), let colonIdx = raw.lastIndex(of: ":") else { return nil }
        let hostPart = String(raw[..<colonIdx])
        let portStr = String(raw[raw.index(after: colonIdx)...])
        guard let port = Int(portStr), port > 0 && port <= 65535 else { return nil }
        return (hostPart.isEmpty ? "*" : hostPart, port)
    }

    private static func isLoopbackBind(_ host: String) -> Bool {
        let lower = host.lowercased()
        return lower == "127.0.0.1"
            || lower.hasPrefix("127.")
            || lower == "[::1]"
            || lower == "::1"
            || lower.contains("%lo0")
            || lower == "localhost"
    }

    private static func portHint(port: Int, process: String) -> String {
        switch port {
        case 22: return "SSH 远程登录"
        case 53: return "DNS 服务"
        case 80, 8080, 8000, 8888: return "HTTP Web 服务"
        case 443, 8443: return "HTTPS 服务"
        case 139, 445: return "SMB 文件共享"
        case 548: return "AFP 文件共享"
        case 631: return "CUPS 打印服务"
        case 1080, 1086, 1087, 10808: return "SOCKS/HTTP 代理"
        case 3000, 3001, 4200, 4321, 5000, 5173, 5174, 8081: return "本地前端/开发服务"
        case 3306: return "MySQL 数据库"
        case 5432: return "PostgreSQL 数据库"
        case 5900: return "屏幕共享 (VNC)"
        case 6152, 6153: return "Surge 本地代理"
        case 6379: return "Redis 缓存"
        case 7890, 7891, 7892, 7897, 7898: return "Clash/mihomo 代理"
        case 9090, 9097: return "代理控制 API"
        case 11434: return "Ollama 本地大模型"
        case 27017: return "MongoDB 数据库"
        default:
            let lp = process.lowercased()
            if lp.contains("node") || lp.contains("bun") || lp.contains("deno") || lp.contains("vite") {
                return "前端/Node 服务"
            }
            if lp.contains("python") || lp.contains("uvicorn") {
                return "Python 服务"
            }
            if lp.contains("docker") || lp.contains("orbstack") {
                return "容器端口映射"
            }
            return ""
        }
    }
}
