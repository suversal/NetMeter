import Darwin
import Foundation

struct IfStat: Equatable, Sendable {
    var ibytes: UInt64
    var obytes: UInt64
}

/// 带超时保护的子进程执行器（防止管道满死锁、僵尸进程或挂起；超时强制 SIGTERM + SIGKILL）
enum SafeProcessRunner {
    struct Output {
        let status: Int32
        let timedOut: Bool
        let stdout: Data
    }

    static func run(executable: String, arguments: [String], timeout: TimeInterval = 8.0) -> Output? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: executable)
        p.arguments = arguments
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice

        do {
            try p.run()
        } catch {
            try? pipe.fileHandleForReading.close()
            try? pipe.fileHandleForWriting.close()
            return nil
        }

        let pid = p.processIdentifier
        final class TimeoutFlag: @unchecked Sendable {
            private let lock = NSLock()
            private var value = false
            func mark() { lock.lock(); value = true; lock.unlock() }
            func get() -> Bool { lock.lock(); defer { lock.unlock() }; return value }
        }
        let flag = TimeoutFlag()

        let watchdog = DispatchWorkItem {
            flag.mark()
            if p.isRunning {
                p.terminate()
                usleep(200_000)
                if p.isRunning && pid > 0 {
                    kill(pid, SIGKILL)
                }
            }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: watchdog)

        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        watchdog.cancel()
        try? pipe.fileHandleForReading.close()

        return Output(status: p.terminationStatus, timedOut: flag.get(), stdout: data)
    }
}

/// 读取内核物理网卡计数器（完整保留 PRD 第 1 节已验证逻辑）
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

    /// 新版 macOS 对普通 App 返回的 sysctl 计数器在 32 位（4GB）回绕并按 1KB 取整，
    /// 采用回绕感知算法计算增量（采样间隔 ≤ 2 秒）。
    static func delta(_ cur: UInt64, _ prev: UInt64) -> UInt64 {
        if cur >= prev { return cur - prev }
        let wrap: UInt64 = 1 << 32
        if prev < wrap && cur < wrap { return cur + wrap - prev }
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
