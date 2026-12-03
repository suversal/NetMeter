import Darwin
import Foundation

struct IfStat: Equatable, Sendable {
    var ibytes: UInt64
    var obytes: UInt64
}

/// 带超时保护与进程组清理的子进程执行器（防止管道满死锁、孙进程残留持有管道或挂起）
enum SafeProcessRunner {
    struct Output: Sendable {
        let status: Int32
        let timedOut: Bool
        let stdout: Data
    }

    static func run(
        executable: String,
        arguments: [String],
        environment: [String: String]? = nil,
        timeout: TimeInterval = 8.0,
        maxStdoutBytes: Int = 16 * 1024 * 1024
    ) -> Output? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: executable)
        p.arguments = arguments
        if let environment {
            p.environment = environment
        }
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice

        // 放入独立进程组（通过进程自身 pid 信号与管道强制关闭兜底，避免 /bin/sh 孙进程锁死 read）
        do {
            try p.run()
        } catch {
            try? pipe.fileHandleForReading.close()
            try? pipe.fileHandleForWriting.close()
            return nil
        }

        let pid = p.processIdentifier
        if pid > 0 {
            _ = setpgid(pid, pid)
        }
        // 父进程立即关闭自身持有的管道写端副本，确保子进程退出或超时终止时可及时观测管道状态
        try? pipe.fileHandleForWriting.close()

        let readHandle = pipe.fileHandleForReading
        let readFD = readHandle.fileDescriptor
        let oldFlags = fcntl(readFD, F_GETFL, 0)
        if oldFlags >= 0 {
            _ = fcntl(readFD, F_SETFL, oldFlags | O_NONBLOCK)
        }
        defer { try? readHandle.close() }

        let deadline = CFAbsoluteTimeGetCurrent() + max(0.02, timeout)
        var didTimeOut = false
        var buffer = Data()
        var chunkBuf = [UInt8](repeating: 0, count: 65_536)

        while true {
            let now = CFAbsoluteTimeGetCurrent()
            let remainingSec = deadline - now
            if remainingSec <= 0 {
                didTimeOut = true
                break
            }
            let waitMs = Int32(min(250.0, max(1.0, ceil(remainingSec * 1000.0))))
            var pfd = pollfd(fd: readFD, events: Int16(POLLIN | POLLHUP | POLLERR), revents: 0)
            let pr = Darwin.poll(&pfd, 1, waitMs)
            if pr < 0 {
                if errno == EINTR { continue }
                break
            }
            if pr == 0 {
                if CFAbsoluteTimeGetCurrent() >= deadline {
                    didTimeOut = true
                    break
                }
                if !p.isRunning {
                    // 子进程已退出且无可读字节（防止残留孙进程继承 stdout 无限阻塞）
                    break
                }
                continue
            }

            let n = Darwin.read(readFD, &chunkBuf, chunkBuf.count)
            if n > 0 {
                if buffer.count < maxStdoutBytes {
                    let keep = min(n, maxStdoutBytes - buffer.count)
                    buffer.append(contentsOf: chunkBuf[0..<keep])
                }
            } else if n == 0 {
                break
            } else {
                if errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK {
                    if !p.isRunning { break }
                    continue
                }
                break
            }
        }

        var exitCode: Int32 = 0
        if didTimeOut {
            if pid > 0 {
                _ = kill(-pid, SIGTERM)
            }
            if p.isRunning {
                p.terminate()
            }
            // 有界非阻塞收割（最多 ~45ms），避免孙进程持有管道或进程僵死拖慢超时返回
            var reaped = false
            var rawStatus: Int32 = 0
            if pid > 0 {
                for _ in 0..<6 {
                    let w = waitpid(pid, &rawStatus, WNOHANG)
                    if w == pid || w < 0 {
                        reaped = true
                        break
                    }
                    usleep(5_000)
                }
                if !reaped {
                    _ = kill(-pid, SIGKILL)
                    _ = kill(pid, SIGKILL)
                    for _ in 0..<8 {
                        let w = waitpid(pid, &rawStatus, WNOHANG)
                        if w == pid || w < 0 {
                            reaped = true
                            break
                        }
                        usleep(3_000)
                    }
                }
            }
            exitCode = p.isRunning ? -1 : p.terminationStatus
        } else {
            // 管道已正常读到 EOF（未超时）：让 Foundation.Process 自身的 kqueue 收割器回收子进程（切勿提前调 waitpid 抢走僵尸导致 p.isRunning 卡住误判超时）
            let reapDeadline = CFAbsoluteTimeGetCurrent() + min(0.25, max(0.04, deadline - CFAbsoluteTimeGetCurrent()))
            while p.isRunning && CFAbsoluteTimeGetCurrent() < reapDeadline {
                usleep(2_000)
            }
            if p.isRunning {
                if CFAbsoluteTimeGetCurrent() >= deadline {
                    didTimeOut = true
                }
                if pid > 0 {
                    _ = kill(-pid, SIGKILL)
                    _ = kill(pid, SIGKILL)
                }
                for _ in 0..<10 where p.isRunning {
                    usleep(2_000)
                }
            }
            exitCode = p.isRunning ? 0 : p.terminationStatus
        }

        return Output(status: exitCode, timedOut: didTimeOut, stdout: buffer)
    }
}

/// 读取内核物理网卡计数器（支持 32 位真回绕与网卡拔插重置甄别）
enum Counters {
    private static let rtmIfInfo2: Int32 = 0x12   // RTM_IFINFO2
    private static let netRtIfList2: Int32 = 6    // NET_RT_IFLIST2

    static func interfaces() -> [String: IfStat] {
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, 0, netRtIfList2, 0]
        var len = 0
        guard sysctl(&mib, 6, nil, &len, nil, 0) == 0, len > 0 else { return [:] }
        var buf = [UInt8](repeating: 0, count: len)
        guard sysctl(&mib, 6, &buf, &len, nil, 0) == 0 else { return [:] }

        var out: [String: IfStat] = [:]
        buf.withUnsafeBytes { raw in
            var off = 0
            while off + MemoryLayout<if_msghdr>.size <= len {
                let h = raw.loadUnaligned(fromByteOffset: off, as: if_msghdr.self)
                let msglen = Int(h.ifm_msglen)
                if msglen <= 0 { break }
                if Int32(h.ifm_type) == rtmIfInfo2,
                   off + MemoryLayout<if_msghdr2>.size <= len {
                    let m = raw.loadUnaligned(fromByteOffset: off, as: if_msghdr2.self)
                    var nb = [CChar](repeating: 0, count: Int(IF_NAMESIZE) + 1)
                    if if_indextoname(UInt32(m.ifm_index), &nb) != nil {
                        out[String(cString: nb)] = IfStat(
                            ibytes: m.ifm_data.ifi_ibytes,
                            obytes: m.ifm_data.ifi_obytes
                        )
                    }
                }
                off += msglen
            }
        }
        return out
    }

    /// 只统计物理网卡（Wi-Fi / 以太网 / 蜂窝）：en*、pdp_ip*
    /// 排除 lo0、utun*（VPN/代理隧道，避免与 en0 重复计算）、awdl、bridge、llw、anpi 等
    static func isCounted(_ name: String) -> Bool {
        name.hasPrefix("en") || name.hasPrefix("pdp_ip")
    }

    static func countedInterfaces() -> [String: IfStat] {
        interfaces().filter { isCounted($0.key) }
    }

    /// 新版 macOS 对普通 App 返回的 sysctl 计数器在 32 位（4 GiB）回绕并按 1 KB 取整。
    /// 区分「真实 32 位溢出回绕」与「USB 网卡拔插 / 驱动重置归零」：
    /// 仅当回绕跨越量不超过物理链路合理上限（按 25 Gbps * dt 兼容万兆/雷雳电桥高速链路，下限 256 MiB）且前值接近 4 GiB 高位时才视为回绕，否则按重置处理。
    static func delta(_ cur: UInt64, _ prev: UInt64, dt: TimeInterval = 2.0) -> UInt64 {
        if cur >= prev { return cur - prev }
        let wrap: UInt64 = 1 << 32
        if prev < wrap && cur < wrap {
            let wrapCandidate = cur &+ wrap - prev
            let clampedDt = min(max(dt, 0.5), 15.0)
            let maxPlausibleBytes = max(UInt64(256 * 1024 * 1024), UInt64(clampedDt * 3_125_000_000.0))
            // 真回绕前值必然处于 32 位高半区（≥ 2 GiB）且单周期增量在物理带宽上限内
            if prev >= (wrap / 2) && wrapCandidate <= maxPlausibleBytes {
                return wrapCandidate
            }
        }
        return cur
    }

    static func readNetstatBytes64() -> [String: IfStat] {
        netstat()
    }

    /// 系统自带 /usr/sbin/netstat -ibn 获取真实 64 位计数基线（从行尾取列，兼容空 Address 列）
    static func netstat() -> [String: IfStat] {
        guard let res = SafeProcessRunner.run(executable: "/usr/sbin/netstat", arguments: ["-ibn"], timeout: 5.0),
              !res.timedOut,
              let text = String(data: res.stdout, encoding: .utf8) else {
            return [:]
        }
        var out: [String: IfStat] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            let f = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
            // Name Mtu Network Address Ipkts Ierrs Ibytes Opkts Oerrs Obytes Coll
            guard f.count >= 10, f[2].hasPrefix("<Link#"),
                  let ib = UInt64(f[f.count - 5]),
                  let ob = UInt64(f[f.count - 2]) else { continue }
            let name = f[0].replacingOccurrences(of: "*", with: "")
            if out[name] == nil {
                out[name] = IfStat(ibytes: ib, obytes: ob)
            }
        }
        return out
    }

    static func bootTime() -> Int {
        var tv = timeval()
        var size = MemoryLayout<timeval>.size
        var mib: [Int32] = [CTL_KERN, KERN_BOOTTIME]
        sysctl(&mib, 2, &tv, &size, nil, 0)
        return Int(tv.tv_sec)
    }
}
