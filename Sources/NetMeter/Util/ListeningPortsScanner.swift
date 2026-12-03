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
        var merged: [String: ListeningPortItem] = [:]

        // 1. 先通过 lsof 扫描当前用户可见进程（包含完整命令行名称）
        if let out = SafeProcessRunner.run(
            executable: "/usr/sbin/lsof",
            arguments: ["-nP", "-iTCP", "-sTCP:LISTEN", "-F", "pcnPT"],
            timeout: 4.0
        ), !out.timedOut, !out.stdout.isEmpty {
            let text = String(decoding: out.stdout, as: UTF8.self)
            var curPID: Int32 = 0
            var curCmd: String = ""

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
                    upsertListeningEntry(
                        merged: &merged,
                        pid: curPID,
                        rawProcess: curCmd,
                        host: parsed.host,
                        port: parsed.port
                    )
                default:
                    break
                }
            }
        }

        // 2. 补充 /usr/sbin/netstat -anv -p tcp 的 LISTEN 行：
        //    普通权限下 lsof 无法看到 root / launchd 持有的系统级监听套接字（如 sshd :22、smbd :445、screensharingd :5900、cupsd :631），
        //    而 macOS 内核套接字表通过 netstat -anv 可完整返回 Local Address 与 process:pid。
        if let nsOut = SafeProcessRunner.run(
            executable: "/usr/sbin/netstat",
            arguments: ["-anv", "-p", "tcp"],
            timeout: 3.5
        ), !nsOut.timedOut, !nsOut.stdout.isEmpty {
            let nsText = String(decoding: nsOut.stdout, as: UTF8.self)
            for rawLine in nsText.split(whereSeparator: \.isNewline) {
                guard rawLine.contains("LISTEN") else { continue }
                guard let entry = parseNetstatListenLine(String(rawLine)) else { continue }
                upsertListeningEntry(
                    merged: &merged,
                    pid: entry.pid,
                    rawProcess: entry.process,
                    host: entry.host,
                    port: entry.port
                )
            }
        }

        // 3. 针对新系统对非平台签名进程裁剪 pcblist 且普通权限 lsof 不可见 root/launchd 套接字的情况，
        //    对 macOS 常见系统守护端口并发做微秒级本机回环 + 局域网网卡非阻塞握手核验，确保 SSH / 屏幕共享 / SMB / CUPS 零漏报且准确区分「全部接口 vs 仅本机」。
        let existingPorts = Set(merged.values.map(\.port))
        let systemCandidatePorts = [22, 80, 443, 445, 548, 631, 3283, 3306, 5432, 5900].filter { !existingPorts.contains($0) }
        if !systemCandidatePorts.isEmpty {
            let lanIP = primaryLANIPv4Address()
            let lock = NSLock()
            let group = DispatchGroup()
            var detected: [(port: Int, exposedLAN: Bool)] = []

            for p in systemCandidatePorts {
                group.enter()
                DispatchQueue.global(qos: .utility).async {
                    let loOpen = isLocalPortAcceptingTCP(ipv4: "127.0.0.1", port: p, timeoutMs: 65)
                    let lanOpen = !lanIP.isEmpty ? isLocalPortAcceptingTCP(ipv4: lanIP, port: p, timeoutMs: 65) : false
                    if loOpen || lanOpen {
                        lock.lock()
                        detected.append((p, lanOpen))
                        lock.unlock()
                    }
                    group.leave()
                }
            }
            group.wait()

            for hit in detected {
                upsertListeningEntry(
                    merged: &merged,
                    pid: 1,
                    rawProcess: "launchd",
                    host: hit.exposedLAN ? "*" : "127.0.0.1",
                    port: hit.port
                )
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

    private static func upsertListeningEntry(
        merged: inout [String: ListeningPortItem],
        pid: Int32,
        rawProcess: String,
        host: String,
        port: Int
    ) {
        let key = "\(pid):\(port)"
        let exposed = !isLoopbackBind(host)
        if var existing = merged[key] {
            if !existing.bindAddresses.contains(host) {
                existing.bindAddresses.append(host)
            }
            if exposed { existing.isExposedToLAN = true }
            merged[key] = existing
        } else {
            let effectiveRaw = friendlySystemDaemonName(rawProcess: rawProcess, pid: pid, port: port)
            let resolved = AppResolver.shared.resolve(rawName: effectiveRaw, pid: pid)
            let shownName = (pid == 1 && effectiveRaw != rawProcess) ? effectiveRaw : resolved.displayName
            merged[key] = ListeningPortItem(
                pid: pid,
                rawProcess: effectiveRaw,
                displayName: shownName,
                bundleId: resolved.bundleId,
                path: resolved.path,
                port: port,
                bindAddresses: [host],
                isExposedToLAN: exposed,
                serviceHint: portHint(port: port, process: effectiveRaw)
            )
        }
    }

    private static func friendlySystemDaemonName(rawProcess: String, pid: Int32, port: Int) -> String {
        guard pid == 1 || rawProcess == "launchd" else { return rawProcess }
        switch port {
        case 22: return "sshd (launchd)"
        case 139, 445: return "smbd (launchd)"
        case 548: return "AppleFileServer (launchd)"
        case 631: return "cupsd (launchd)"
        case 3283: return "ARDAgent (远程管理)"
        case 5900: return "screensharingd (launchd)"
        default: return rawProcess
        }
    }

    private static func parseNetstatListenLine(_ line: String) -> (pid: Int32, process: String, host: String, port: Int)? {
        let cols = line.split(omittingEmptySubsequences: true, whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        // Proto(0) Recv-Q(1) Send-Q(2) LocalAddr(3) ForeignAddr(4) State(5) rxbytes(6) txbytes(7) rhiwat(8) shiwat(9) process:pid(10...)
        guard cols.count >= 11,
              cols[0].hasPrefix("tcp"),
              cols[5] == "LISTEN",
              let localParsed = parseNetstatLocalAddress(cols[3], isIPv6Proto: cols[0] == "tcp6") else {
            return nil
        }

        // process:pid 字段中的进程名可能包含空格（如 "Adobe Desktop Se:1380"），从第 10 列起定位首个末尾为 ":<正整数PID>" 的字段
        for idx in 10..<cols.count {
            let tok = cols[idx]
            guard let colonIdx = tok.lastIndex(of: ":") else { continue }
            let pidStr = String(tok[tok.index(after: colonIdx)...])
            guard !pidStr.isEmpty, pidStr.allSatisfy(\.isNumber), let pid = Int32(pidStr), pid >= 1 else {
                continue
            }
            let headPart = String(tok[..<colonIdx])
            let prefixWords = idx > 10 ? cols[10..<idx].joined(separator: " ") : ""
            let procName = prefixWords.isEmpty ? headPart : "\(prefixWords) \(headPart)"
            let cleanProc = procName.trimmingCharacters(in: .whitespaces)
            return (pid, cleanProc.isEmpty ? "system" : cleanProc, localParsed.host, localParsed.port)
        }
        return nil
    }

    private static func parseNetstatLocalAddress(_ raw: String, isIPv6Proto: Bool) -> (host: String, port: Int)? {
        // netstat -an 使用最后一个 '.' 分隔地址与端口，如 "*.22", "127.0.0.1.7897", "::1.631", "fe80::1%lo0.49152"
        guard let dotIdx = raw.lastIndex(of: ".") else { return nil }
        let hostPart = String(raw[..<dotIdx])
        let portStr = String(raw[raw.index(after: dotIdx)...])
        guard let port = Int(portStr), (1...65535).contains(port) else { return nil }
        if hostPart.isEmpty || hostPart == "*" {
            return (isIPv6Proto ? "[::]" : "*", port)
        }
        return (hostPart, port)
    }

    /// 优雅终止或强制杀死目标进程（发送信号前强校验 proc_pidpath 可执行路径/名称一致性，杜绝缓存延迟下 PID 复用误杀）
    @MainActor
    static func terminateProcess(pid: Int32, force: Bool, expectedNameOrPath: String? = nil) -> Bool {
        guard pid > 1 && pid != ProcessInfo.processInfo.processIdentifier else { return false }
        if let expected = expectedNameOrPath?.trimmingCharacters(in: .whitespacesAndNewlines), !expected.isEmpty {
            var pathBuf = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
            let ret = proc_pidpath(pid, &pathBuf, UInt32(pathBuf.count))
            // 若指定了预期进程名/路径，则 proc_pidpath 失败（进程已退出或无权限核实）或路径不匹配时必须立即中止！
            guard ret > 0 else { return false }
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
        case 3283: return "Apple 远程管理 (ARD)"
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

    private static func primaryLANIPv4Address() -> String {
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>? = nil
        guard getifaddrs(&ifaddrPtr) == 0, let first = ifaddrPtr else { return "" }
        defer { freeifaddrs(ifaddrPtr) }

        var cur: UnsafeMutablePointer<ifaddrs>? = first
        while let p = cur {
            let ifa = p.pointee
            cur = ifa.ifa_next
            let flags = Int32(ifa.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0,
                  let addr = ifa.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else {
                continue
            }
            let name = String(cString: ifa.ifa_name)
            guard name.hasPrefix("en") else { continue }
            var sin = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
            var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            if inet_ntop(AF_INET, &sin.sin_addr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil {
                let ip = String(cString: buf)
                if !ip.hasPrefix("169.254.") && !ip.hasPrefix("127.") {
                    return ip
                }
            }
        }
        return ""
    }

    private static func isLocalPortAcceptingTCP(ipv4: String, port: Int, timeoutMs: Int32) -> Bool {
        guard (1...65535).contains(port) else { return false }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(port).bigEndian
        guard inet_pton(AF_INET, ipv4, &addr.sin_addr) == 1 else { return false }

        let sock = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard sock >= 0 else { return false }
        defer { close(sock) }

        var one: Int32 = 1
        _ = setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        let flags = fcntl(sock, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(sock, F_SETFL, flags | O_NONBLOCK)
        }

        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.connect(sock, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if rc == 0 { return true }
        guard errno == EINPROGRESS else { return false }

        var pfd = pollfd(fd: sock, events: Int16(POLLOUT), revents: 0)
        let pr = Darwin.poll(&pfd, 1, timeoutMs)
        guard pr > 0 && (pfd.revents & Int16(POLLOUT)) != 0 else { return false }

        var soErr: Int32 = 0
        var errLen = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(sock, SOL_SOCKET, SO_ERROR, &soErr, &errLen) == 0 else { return false }
        return soErr == 0
    }
}
