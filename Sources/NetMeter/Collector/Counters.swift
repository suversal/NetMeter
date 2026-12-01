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
        timeout: TimeInterval = 8.0,
        maxStdoutBytes: Int = 16 * 1024 * 1024
    ) -> Output? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: executable)
        p.arguments = arguments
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

        final class TimeoutState: @unchecked Sendable {
            private let lock = NSLock()
            private var timedOut = false
            func mark() { lock.lock(); timedOut = true; lock.unlock() }
            func get() -> Bool { lock.lock(); defer { lock.unlock() }; return timedOut }
        }
        let state = TimeoutState()
        let readHandle = pipe.fileHandleForReading

        let watchdog = DispatchWorkItem {
            state.mark()
            if pid > 0 {
                _ = kill(-pid, SIGTERM)
            }
            if p.isRunning {
                p.terminate()
            }
            usleep(150_000)
            if pid > 0 {
                _ = kill(-pid, SIGKILL)
                _ = kill(pid, SIGKILL)
            }
            // 关闭读端以唤醒可能被残留孙进程阻塞的阻塞读循环
            try? readHandle.close()
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: watchdog)

        var buffer = Data()
        let chunkSize = 65_536
        while true {
            let chunk: Data?
            do {
                chunk = try readHandle.read(upToCount: chunkSize)
            } catch {
                break
            }
            guard let chunk, !chunk.isEmpty else { break }
            if buffer.count < maxStdoutBytes {
                let remain = maxStdoutBytes - buffer.count
                buffer.append(chunk.prefix(remain))
            }
        }

        p.waitUntilExit()
        watchdog.cancel()
        try? readHandle.close()

        return Output(status: p.terminationStatus, timedOut: state.get(), stdout: buffer)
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
    /// 仅当回绕跨越量不超过物理链路合理上限（默认按 5 Gbps * dt，下限 256 MiB）且前值接近 4 GiB 高位时才视为回绕，否则按重置处理。
    static func delta(_ cur: UInt64, _ prev: UInt64, dt: TimeInterval = 2.0) -> UInt64 {
        if cur >= prev { return cur - prev }
        let wrap: UInt64 = 1 << 32
        if prev < wrap && cur < wrap {
            let wrapCandidate = cur &+ wrap - prev
            let clampedDt = min(max(dt, 0.5), 15.0)
            let maxPlausibleBytes = max(UInt64(256 * 1024 * 1024), UInt64(clampedDt * 625_000_000.0))
            // 真回绕前值必然处于 32 位高半区（≥ 2 GiB）且单周期增量在物理带宽上限内
            if prev >= (wrap / 2) && wrapCandidate <= maxPlausibleBytes {
                return wrapCandidate
            }
        }
        return cur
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
