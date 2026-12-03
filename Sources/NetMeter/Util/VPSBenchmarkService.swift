import AppKit
import Darwin
import Foundation
import SwiftUI

// MARK: - VPS Pre-Purchase Direct Benchmark Models

struct VPSBackboneHop: Identifiable, Equatable, Sendable {
    var id: Int { hopIndex }
    let hopIndex: Int
    let ip: String
    let rttMs: Double?
    let routeTag: String            // 如 "🌟 电信 CN2 GIA 精品网 (59.43.*)" / "电信 163 普通骨干 (202.97.*)"
    let isPremiumBackbone: Bool
}

struct VPSStressSample: Identifiable, Equatable, Sendable {
    let id: Int
    let icmpMs: Double?
    let tcpMs: Double?
    let tcpRefusedAlive: Bool       // 收到 RST 说明端口未开但三层/四层直连畅通
}

struct VPSBenchmarkReport: Equatable, Sendable {
    var targetInput: String = ""
    var resolvedIP: String = ""
    var boundInterfaceBSD: String = "en0"
    var tcpPort: UInt16 = 443
    var totalRounds: Int = 20
    var completedRounds: Int = 0
    var isRunning: Bool = false
    var isCompleted: Bool = false
    var statusPhaseText: String = "输入卖家提供的测试 IP，强制走本机物理网卡直连验机（自动绕过 Clash/Surge TUN）"
    var errorMessage: String? = nil

    var samples: [VPSStressSample] = []
    var backboneHops: [VPSBackboneHop] = []
    var detectedRouteSummary: String = "待探测去程骨干网"
    var hasPremiumBackbone: Bool = false

    // 统计指标
    var minLatencyMs: Double? = nil
    var avgLatencyMs: Double? = nil
    var p95LatencyMs: Double? = nil
    var jitterMs: Double? = nil
    var icmpLossPercent: Double = 0
    var tcpLossPercent: Double = 0
    var icmpCheatSuspected: Bool = false
    var portBlockedSuspected: Bool = false

    // IP 血统与黑名单联动
    var profile: ExitIPProfile? = nil
    var blacklist: IPBlacklistAuditReport? = nil
    var deepIntel: ExitDeepIntelligenceReport? = nil

    // 买前综合评级
    var grade: String = "—"         // S / A / B / C / D
    var gradeTitle: String = "待验机"
    var verdictDetail: String = ""
    var level: InsightLevel = .normal
}

// MARK: - VPS Pre-Purchase Benchmark Service

@MainActor
final class VPSBenchmarkService: ObservableObject {
    @Published var report: VPSBenchmarkReport = VPSBenchmarkReport()
    private var activeTask: Task<Void, Never>? = nil
    private var activeRouteTask: Task<(hops: [VPSBackboneHop], summary: String, hasPremium: Bool), Never>? = nil
    private var activeIntelTask: Task<(ExitIPProfile?, IPBlacklistAuditReport, ExitDeepIntelligenceReport), Never>? = nil
    private var runGeneration: UInt64 = 0

    func cancelBenchmark() {
        runGeneration &+= 1
        activeTask?.cancel()
        activeTask = nil
        activeRouteTask?.cancel()
        activeRouteTask = nil
        activeIntelTask?.cancel()
        activeIntelTask = nil
        if report.isRunning {
            report.isRunning = false
            report.statusPhaseText = "已取消压测"
        }
    }

    func startBenchmark(rawTarget: String, tcpPort: UInt16 = 443, preferredPhysicalBSD: String = "") {
        let trimmed = rawTarget.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        runGeneration &+= 1
        let gen = runGeneration
        activeTask?.cancel()
        activeRouteTask?.cancel()
        activeRouteTask = nil
        activeIntelTask?.cancel()
        activeIntelTask = nil

        let physBSD = Self.resolveActivePhysicalInterfaceBSD(preferred: preferredPhysicalBSD)
        var initial = VPSBenchmarkReport()
        initial.targetInput = trimmed
        initial.tcpPort = tcpPort == 0 ? 443 : tcpPort
        initial.boundInterfaceBSD = physBSD
        initial.isRunning = true
        initial.statusPhaseText = "正在通过物理网卡 \(physBSD) 直连 DNS 解析目标地址并绕过本地代理…"
        report = initial

        activeTask = Task { [weak self] in
            guard let self else { return }
            let resolved = await Task.detached(priority: .userInitiated) {
                NetworkDiagnosticsService.resolveHostViaBoundUDPDNS(trimmed, interfaceBSD: physBSD, ipv6: false)
            }.value

            guard !Task.isCancelled else { return }
            guard let ip = resolved, ip.contains("."), !LANClassifier.isFakeIP(ip, isV6: false) else {
                await MainActor.run {
                    guard self.runGeneration == gen else { return }
                    self.report.isRunning = false
                    self.report.errorMessage = "无法将「\(trimmed)」解析为合法非 Fake-IP 的公网 IPv4 地址，请检查输入域名或候选 VPS IPv4 测试地址。"
                }
                return
            }

            await MainActor.run {
                guard self.runGeneration == gen else { return }
                self.report.resolvedIP = ip
                self.report.statusPhaseText = "并发执行：① 物理网卡去程骨干路由追踪 · ② IP 血统黑名单核查 · ③ 20 轮 ICMP+TCP 真握手压测…"
            }

            // 后台并发启动：① 去程路由追踪 + ② IP 纯净度/BGP 深查（保存句柄确保取消时一并终止）
            let rTask = Task.detached(priority: .userInitiated) {
                Self.traceDirectBackboneHopsSync(ip: ip, interfaceBSD: physBSD)
            }
            let iTask = Task.detached(priority: .userInitiated) { () -> (ExitIPProfile?, IPBlacklistAuditReport, ExitDeepIntelligenceReport) in
                let prof = await IPPrivacyAuditService.fetchResilientIPProfileAsync(for: ip, fallbackBili: nil)
                async let bl = IPAllInOneProbesEngine.evaluateBlacklistAndNativeness(
                    targetIP: ip,
                    geoCountryCode: prof?.countryCode ?? "",
                    isHosting: prof?.isHostingDatacenter ?? true,
                    isProxyFlagged: prof?.isProxyFlagged ?? false
                )
                async let deep = IPDeepIntelligenceEngine.evaluateExitDeepIntelligence(
                    profile: prof,
                    cfTrace: nil,
                    isLocalExitMode: false
                )
                return await (prof, bl, deep)
            }
            await MainActor.run {
                guard self.runGeneration == gen else {
                    rTask.cancel()
                    iTask.cancel()
                    return
                }
                self.activeRouteTask = rTask
                self.activeIntelTask = iTask
            }

            // 主循环：连续 20 轮高频物理网卡直连 ICMP + TCP 三次握手对比采样（每轮约 450ms，实时刷新心电图）
            let rounds = 20
            var collected: [VPSStressSample] = []
            collected.reserveCapacity(rounds)

            for i in 1...rounds {
                if Task.isCancelled {
                    rTask.cancel()
                    iTask.cancel()
                    return
                }
                let port = initial.tcpPort
                let sample = await Task.detached(priority: .userInitiated) {
                    let icmp = Self.directBoundPingSync(ip: ip, interfaceBSD: physBSD, timeoutMs: 1100)
                    let tcp = Self.directBoundTCPHandshakeSync(ip: ip, port: port, interfaceBSD: physBSD, timeoutMs: 1200)
                    return VPSStressSample(id: i, icmpMs: icmp, tcpMs: tcp.rttMs, tcpRefusedAlive: tcp.refusedAlive)
                }.value

                if Task.isCancelled {
                    rTask.cancel()
                    iTask.cancel()
                    return
                }
                collected.append(sample)
                let snapSamples = collected
                await MainActor.run {
                    guard self.runGeneration == gen else { return }
                    self.report.samples = snapSamples
                    self.report.completedRounds = i
                    self.report.statusPhaseText = "正在通过物理网卡 \(physBSD) 直连压测 (\(i)/\(rounds)) — 实时对比 ICMP 与 TCP:\(port) 握手表现…"
                    self.recomputeLiveMetrics()
                }
                if i < rounds {
                    try? await Task.sleep(nanoseconds: 240_000_000)
                }
            }

            let traceRes = await rTask.value
            let (prof, blRep, deepRep) = await iTask.value
            if Task.isCancelled { return }

            await MainActor.run {
                guard self.runGeneration == gen else { return }
                self.activeRouteTask = nil
                self.activeIntelTask = nil
                self.report.backboneHops = traceRes.hops
                self.report.detectedRouteSummary = traceRes.summary
                self.report.hasPremiumBackbone = traceRes.hasPremium
                self.report.profile = prof
                self.report.blacklist = blRep
                self.report.deepIntel = deepRep
                self.report.isRunning = false
                self.report.isCompleted = true
                self.recomputeLiveMetrics()
                self.finalizeGrade()
            }
        }
    }

    private func recomputeLiveMetrics() {
        let s = report.samples
        guard !s.isEmpty else { return }

        let icmpVals = s.compactMap(\.icmpMs)
        let tcpVals = s.compactMap(\.tcpMs)
        let primaryVals = !tcpVals.isEmpty ? tcpVals : icmpVals

        report.icmpLossPercent = Double(s.count - icmpVals.count) / Double(s.count) * 100.0
        report.tcpLossPercent = Double(s.count - tcpVals.count) / Double(s.count) * 100.0

        if !primaryVals.isEmpty {
            let sorted = primaryVals.sorted()
            report.minLatencyMs = sorted.first
            let avg = primaryVals.reduce(0, +) / Double(primaryVals.count)
            report.avgLatencyMs = avg
            let p95Idx = min(sorted.count - 1, max(0, Int(ceil(Double(sorted.count) * 0.95)) - 1))
            report.p95LatencyMs = sorted[p95Idx]

            if primaryVals.count >= 2 {
                var diffs: Double = 0
                for idx in 1..<primaryVals.count {
                    diffs += abs(primaryVals[idx] - primaryVals[idx - 1])
                }
                report.jitterMs = diffs / Double(primaryVals.count - 1)
            } else {
                report.jitterMs = 0
            }
        }

        // 识破机房「ICMP 高优限速作弊」与「TCP 端口被墙」
        if !icmpVals.isEmpty && !tcpVals.isEmpty {
            let icmpAvg = icmpVals.reduce(0, +) / Double(icmpVals.count)
            let tcpAvg = tcpVals.reduce(0, +) / Double(tcpVals.count)
            report.icmpCheatSuspected = (tcpAvg - icmpAvg > 55.0) || (report.tcpLossPercent - report.icmpLossPercent >= 20.0)
        }
        report.portBlockedSuspected = (report.icmpLossPercent <= 20.0 && report.tcpLossPercent >= 95.0)
    }

    private func finalizeGrade() {
        let effectiveLoss = !report.samples.compactMap(\.tcpMs).isEmpty ? report.tcpLossPercent : report.icmpLossPercent
        let avgMs = report.avgLatencyMs ?? 999
        let jitter = report.jitterMs ?? 99
        let listedCount = report.blacklist?.hitCount ?? 0

        if report.icmpLossPercent >= 95.0 && report.tcpLossPercent >= 95.0 {
            report.grade = "D"
            report.gradeTitle = "直连全阻断（疑似 IP 被墙或禁连）"
            report.level = .anomaly
            report.verdictDetail = "物理网卡 \(report.boundInterfaceBSD) 直连下 ICMP 与 TCP:\(report.tcpPort) 全部 100% 超时。该 IP 极可能已被国内防火墙阻断（墙）或机房未开机，切勿直接购买建节点！"
            report.statusPhaseText = "验机完成：直连不可达"
            return
        }

        if report.portBlockedSuspected {
            report.grade = "C"
            report.gradeTitle = "Ping 通但 TCP:\(report.tcpPort) 端口不通（疑似端口被阻断）"
            report.level = .anomaly
            report.verdictDetail = "ICMP Ping 可达，但 TCP \(report.tcpPort) 三次握手全部超时（无 SYN-ACK 且无 RST）。可能是该端口被墙（常见于 22/443 封端口）或机房安全组丢弃，建议改测其他端口核实。"
            report.statusPhaseText = "验机完成：发现 TCP 端口黑洞"
            return
        }

        var score = 100
        // 丢包扣分最重（晚高峰核心痛点）
        if effectiveLoss >= 20 { score -= 48 }
        else if effectiveLoss >= 10 { score -= 32 }
        else if effectiveLoss >= 3 { score -= 14 }

        // 抖动扣分
        if jitter >= 35 { score -= 22 }
        else if jitter >= 15 { score -= 10 }

        // 延迟扣分
        if avgMs >= 280 { score -= 18 }
        else if avgMs >= 195 { score -= 8 }

        // 精品线路加分 / ICMP 作弊与黑名单扣分
        if report.hasPremiumBackbone || (report.deepIntel?.upstreamBadges.contains(where: \.isPremiumRoute) == true) {
            score += 8
        }
        if report.icmpCheatSuspected { score -= 15 }
        if listedCount > 0 { score -= min(18, listedCount * 6) }

        score = max(0, min(100, score))

        if score >= 90 && effectiveLoss == 0 {
            report.grade = "S"
            report.gradeTitle = "神仙直连线路 · 零丢包低抖动"
            report.level = .normal
        } else if score >= 76 {
            report.grade = "A"
            report.gradeTitle = "优质可用 · 直连表现稳健"
            report.level = .normal
        } else if score >= 58 {
            report.grade = "B"
            report.gradeTitle = "普通直连 · 晚高峰可能有波动"
            report.level = .notice
        } else if score >= 40 {
            report.grade = "C"
            report.gradeTitle = "拥塞明显 · 建议配合中转或换线路"
            report.level = .notice
        } else {
            report.grade = "D"
            report.gradeTitle = "严重丢包劣化 · 不建议直连入手"
            report.level = .anomaly
        }

        var notes: [String] = []
        notes.append("直连平均 \(String(format: "%.0f", avgMs)) ms（抖动 ±\(String(format: "%.1f", jitter)) ms，真实丢包 \(String(format: "%.0f%%", effectiveLoss))）")
        notes.append(report.detectedRouteSummary)
        if report.icmpCheatSuspected {
            notes.append("⚠️ 检测到 TCP 握手明显慢于 ICMP Ping，商家可能存在 ICMP 优先级美化")
        }
        if listedCount > 0 {
            notes.append("⚠️ 命中 \(listedCount) 个全球反欺诈黑名单，做落地解锁需谨慎")
        } else if report.blacklist?.nativeness.isNativeIP == true {
            notes.append("✓ 原生归属地 IP 且黑名单全绿")
        }
        report.verdictDetail = notes.joined(separator: " · ")
        report.statusPhaseText = "验机完成（物理网卡 \(report.boundInterfaceBSD) 直连实测）"
    }

    // MARK: - Low-Level Physical Interface Direct Probes (Bypassing Clash/Surge utun)

    nonisolated static func resolveActivePhysicalInterfaceBSD(preferred: String) -> String {
        let p = preferred.trimmingCharacters(in: .whitespacesAndNewlines)
        if p.hasPrefix("en") && if_nametoindex(p) > 0 {
            return p
        }

        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>? = nil
        if getifaddrs(&ifaddrPtr) == 0, let first = ifaddrPtr {
            defer { freeifaddrs(first) }
            var cur: UnsafeMutablePointer<ifaddrs>? = first
            while let entry = cur {
                let name = String(cString: entry.pointee.ifa_name)
                let flags = Int32(entry.pointee.ifa_flags)
                if name.hasPrefix("en"),
                   (flags & IFF_UP) != 0,
                   (flags & IFF_LOOPBACK) == 0,
                   let addr = entry.pointee.ifa_addr,
                   addr.pointee.sa_family == sa_family_t(AF_INET) {
                    var hostBuf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &hostBuf, socklen_t(hostBuf.count), nil, 0, NI_NUMERICHOST) == 0 {
                        let ip = String(cString: hostBuf)
                        if !ip.hasPrefix("127.") && !ip.hasPrefix("169.254.") {
                            return name
                        }
                    }
                }
                cur = entry.pointee.ifa_next
            }
        }
        return "en0"
    }

    nonisolated private static func directBoundPingSync(ip: String, interfaceBSD: String, timeoutMs: Int) -> Double? {
        var args = ["-n", "-c", "1", "-W", "\(max(300, timeoutMs))"]
        if !interfaceBSD.isEmpty && if_nametoindex(interfaceBSD) > 0 {
            args.insert(contentsOf: ["-b", interfaceBSD], at: 0)
        }
        args.append(ip)

        guard let out = SafeProcessRunner.run(
            executable: "/sbin/ping",
            arguments: args,
            timeout: Double(timeoutMs) / 1000.0 + 0.8
        ), !out.timedOut,
        let text = String(data: out.stdout, encoding: .utf8) else {
            return nil
        }

        if let range = text.range(of: #"time=([0-9.]+)\s*ms"#, options: .regularExpression) {
            let sub = String(text[range])
            let numStr = sub
                .replacingOccurrences(of: "time=", with: "")
                .replacingOccurrences(of: "ms", with: "")
                .trimmingCharacters(in: .whitespaces)
            return Double(numStr)
        }
        return nil
    }

    nonisolated private static func directBoundTCPHandshakeSync(
        ip: String,
        port: UInt16,
        interfaceBSD: String,
        timeoutMs: Int
    ) -> (rttMs: Double?, refusedAlive: Bool) {
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard inet_pton(AF_INET, ip, &addr.sin_addr) == 1 else {
            return (nil, false)
        }

        let fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { return (nil, false) }
        defer { close(fd) }

        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        // 关键：通过 IP_BOUND_IF 强制绑定物理网卡（en0），100% 绕过本机 Clash/Surge TUN 虚拟网卡劫持！
        var ifIdx = if_nametoindex(interfaceBSD)
        if ifIdx > 0 {
            setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &ifIdx, socklen_t(MemoryLayout<UInt32>.size))
        }

        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)

        let t0 = DispatchTime.now().uptimeNanoseconds
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }

        if rc == 0 {
            let ms = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000.0
            return (ms, false)
        }
        guard errno == EINPROGRESS else {
            return (nil, false)
        }

        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        let prc = Darwin.poll(&pfd, 1, Int32(timeoutMs))
        guard prc > 0 else {
            return (nil, false) // 真正超时丢包或防火墙丢弃
        }

        let ms = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000.0
        var soErr: Int32 = 0
        var errLen = socklen_t(MemoryLayout<Int32>.size)
        getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &errLen)

        if soErr == 0 {
            return (ms, false)
        } else if soErr == ECONNREFUSED {
            // 远端主机发回 TCP RST，说明物理链路与三层/四层往返畅通，仅目标端口未监听
            return (ms, true)
        }
        return (nil, false)
    }

    nonisolated private static func traceDirectBackboneHopsSync(
        ip: String,
        interfaceBSD: String
    ) -> (hops: [VPSBackboneHop], summary: String, hasPremium: Bool) {
        var args = ["-n", "-q", "1", "-w", "1", "-m", "16"]
        if !interfaceBSD.isEmpty && if_nametoindex(interfaceBSD) > 0 {
            args.insert(contentsOf: ["-i", interfaceBSD], at: 0)
        }
        args.append(ip)

        guard let out = SafeProcessRunner.run(
            executable: "/usr/sbin/traceroute",
            arguments: args,
            timeout: 11.5
        ),
        let text = String(data: out.stdout, encoding: .utf8), !text.isEmpty else {
            return ([], "去程路由追踪超时（部分运营商禁中间跳 ICMP）", false)
        }

        var hops: [VPSBackboneHop] = []
        var foundTags: [String] = []
        var hasPremium = false

        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard let firstChar = line.first, firstChar.isNumber else { continue }
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            guard parts.count >= 2, let hopNum = Int(parts[0]) else { continue }

            let hopIP = parts[1]
            if hopIP == "*" { continue }
            // 跳过家庭局域网第 1 跳网关私网地址避免泄露内网或制造噪音（使用精确 RFC1918 二进制掩码，避免误吃 172.32~172.255 公网跳点）
            if hopNum == 1 && LANClassifier.isPrivateV4(hopIP) {
                continue
            }

            var rtt: Double? = nil
            if parts.count >= 3, let val = Double(parts[2]) {
                rtt = val
            }

            let classified = classifyBackboneHopIP(hopIP)
            if classified.isPremium { hasPremium = true }
            if !classified.shortSummary.isEmpty && !foundTags.contains(classified.shortSummary) {
                foundTags.append(classified.shortSummary)
            }

            hops.append(VPSBackboneHop(
                hopIndex: hopNum,
                ip: hopIP,
                rttMs: rtt,
                routeTag: classified.label,
                isPremiumBackbone: classified.isPremium
            ))
        }

        let summary: String
        if !foundTags.isEmpty {
            summary = "去程骨干识别：" + foundTags.joined(separator: " → ")
        } else if !hops.isEmpty {
            summary = "已捕获 \(hops.count) 个去程公网跳点（未见明显 59.43/9929 精品网特征，属常规直连/国际路由）"
        } else {
            summary = "中间跳响应受限（以直连 TCP/ICMP 压测结果为准）"
        }
        return (hops, summary, hasPremium)
    }

    nonisolated static func classifyBackboneHopIP(_ ip: String) -> (label: String, shortSummary: String, isPremium: Bool) {
        if ip.hasPrefix("59.43.") {
            return ("🌟 电信 CN2 GIA/GT 精品高速网 (AS4809)", "电信 CN2 精品网 (59.43.*)", true)
        }
        if ip.hasPrefix("202.97.") {
            return ("电信 163 国际普通骨干网 (AS4134)", "电信 163 骨干 (202.97.*)", false)
        }
        if ip.hasPrefix("218.105.") || ip.hasPrefix("210.51.") {
            return ("🌟 联通 CUII 精品网 (AS9929)", "联通 AS9929 精品网", true)
        }
        if ip.hasPrefix("219.158.") {
            return ("联通 169 普通国际骨干 (AS4837)", "联通 4837 骨干 (219.158.*)", false)
        }
        if ip.hasPrefix("223.118.") || ip.hasPrefix("223.119.") {
            return ("🌟 移动 CMIN2 精品国际网 (AS58807)", "移动 CMIN2 精品网", true)
        }
        if ip.hasPrefix("223.120.") || ip.hasPrefix("223.121.") {
            return ("移动 CMI 国际骨干网 (AS58453)", "移动 CMI 骨干 (223.120.*)", false)
        }
        if ip.hasPrefix("129.250.") {
            return ("NTT 国际 Tier-1 骨干 (AS2914)", "NTT 国际骨干", false)
        }
        if ip.hasPrefix("4.69.") || ip.hasPrefix("4.68.") {
            return ("Lumen (Level3) 国际骨干 (AS3356)", "Lumen 国际骨干", false)
        }
        if ip.hasPrefix("62.115.") {
            return ("Arelion (Telia) 国际骨干 (AS1299)", "Telia 国际骨干", false)
        }
        if ip.hasPrefix("154.54.") || ip.hasPrefix("38.") {
            return ("Cogent 国际骨干 (AS174)", "Cogent 骨干", false)
        }
        if ip.hasPrefix("184.104.") || ip.hasPrefix("184.105.") || ip.hasPrefix("72.52.") {
            return ("Hurricane Electric 骨干 (AS6939)", "HE 国际骨干", false)
        }
        return ("公网路由节点", "", false)
    }
}

// MARK: - VPS Pre-Purchase Direct Benchmark UI Card

struct VPSPrePurchaseBenchmarkCard: View {
    @ObservedObject var bench: VPSBenchmarkService
    let preferredPhysicalBSD: String
    let maskPublicIPs: Bool
    @Environment(\.colorScheme) private var colorScheme

    @State private var ipInput: String = ""
    @State private var selectedPort: UInt16 = 443

    private func maskIP(_ raw: String) -> String {
        maskPublicIPs ? Fmt.maskIP(raw, masked: true) : raw
    }

    var body: some View {
        let rep = bench.report
        DSCard(padding: DS.Space.md) {
            VStack(alignment: .leading, spacing: DS.Space.md) {
                HStack {
                    Image(systemName: "server.rack")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(DS.Colors.upload)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 5) {
                            Text("VPS 买前物理直连验机与晚高峰稳定性压测")
                                .font(DS.Typography.sectionTitle)
                            DSInfoHint(
                                text: "买 VPS 前无需关代理：底层通过 IP_BOUND_IF 强制绑定本机物理网卡 (en0) 直连候选 IP，自动识别去程是否走 CN2 GIA / 9929 / CMIN2，并用真实 TCP 三次握手识破商家 ICMP 优先级美化。",
                                id: "vps_bench_hint"
                            )
                        }
                        Text("只需卖家提供的 1 个测试 IP：自动绕过本地 Clash/Surge TUN，实测你家宽带直连该机房的真实去程骨干、晚高峰丢包抖动与 IP 纯净度")
                            .font(DS.Typography.secondary)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()
                }

                // 输入栏：目标 IP + 真实握手端口选择 + 开始/停止按钮
                HStack(spacing: DS.Space.xs) {
                    TextField("输入候选 VPS 测试 IP 或域名（例如 154.21.87.1 / speedtest.tokyo.linode.com）", text: $ipInput)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12.5, design: .monospaced))
                        .onSubmit {
                            bench.startBenchmark(rawTarget: ipInput, tcpPort: selectedPort, preferredPhysicalBSD: preferredPhysicalBSD)
                        }

                    Picker("探测端口", selection: $selectedPort) {
                        Text("TCP 443 (HTTPS)").tag(UInt16(443))
                        Text("TCP 22 (SSH)").tag(UInt16(22))
                        Text("TCP 80 (HTTP)").tag(UInt16(80))
                    }
                    .labelsHidden()
                    .frame(width: 156)

                    if rep.isRunning {
                        Button(role: .cancel) {
                            bench.cancelBenchmark()
                        } label: {
                            Label("停止", systemImage: "stop.fill")
                        }
                        .buttonStyle(.bordered)
                        .fixedSize()
                    } else {
                        Button {
                            bench.startBenchmark(rawTarget: ipInput, tcpPort: selectedPort, preferredPhysicalBSD: preferredPhysicalBSD)
                        } label: {
                            Label("开始直连验机", systemImage: "bolt.horizontal.fill")
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(ipInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .fixedSize()
                    }
                }

                if let err = rep.errorMessage {
                    Text(verbatim: err)
                        .font(DS.Typography.secondary)
                        .foregroundStyle(DS.Colors.statusAnomaly)
                } else {
                    Text(verbatim: rep.statusPhaseText)
                        .font(DS.Typography.secondary)
                        .foregroundStyle(rep.isRunning ? DS.Colors.download : .secondary)
                }

                if !rep.samples.isEmpty || rep.isCompleted {
                    // 评级总览 + 4 项硬核指标
                    HStack(spacing: DS.Space.md) {
                        VStack(spacing: 3) {
                            Text("买前推荐度")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(.secondary)
                            Text(verbatim: rep.grade)
                                .font(.system(size: 30, weight: .heavy, design: .rounded))
                                .foregroundStyle(rep.level.color)
                            Text(verbatim: rep.isRunning ? "压测中 \(rep.completedRounds)/\(rep.totalRounds)" : "物理直连评级")
                                .font(.system(size: 9.5))
                                .foregroundStyle(.secondary)
                        }
                        .frame(width: 96, height: 84)
                        .background(rep.level.color.opacity(0.12), in: RoundedRectangle(cornerRadius: DS.Radius.control + 2, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: DS.Radius.control + 2, style: .continuous)
                                .strokeBorder(rep.level.color.opacity(0.38), lineWidth: 1)
                        )

                        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 4), spacing: 8) {
                            vpsMetricBox(
                                title: "直连平均 / P95 延迟",
                                main: rep.avgLatencyMs.map { String(format: "%.0f ms", $0) } ?? "—",
                                sub: rep.p95LatencyMs.map { String(format: "P95 %.0f ms · 最低 %.0f", $0, rep.minLatencyMs ?? $0) } ?? "等待采样",
                                tint: DS.Colors.download
                            )
                            vpsMetricBox(
                                title: "晚高峰抖动 (Jitter)",
                                main: rep.jitterMs.map { String(format: "±%.1f ms", $0) } ?? "—",
                                sub: (rep.jitterMs ?? 0) < 12 ? "波形极稳（适合流式/SSH）" : "存在跨洋拥塞抖动",
                                tint: (rep.jitterMs ?? 0) < 15 ? DS.Colors.statusNormal : DS.Colors.statusNotice
                            )
                            vpsMetricBox(
                                title: "TCP:\(rep.tcpPort) 真实丢包",
                                main: String(format: "%.0f%%", rep.tcpLossPercent),
                                sub: String(format: "ICMP 丢包 %.0f%%", rep.icmpLossPercent),
                                tint: rep.tcpLossPercent == 0 ? DS.Colors.statusNormal : (rep.tcpLossPercent < 10 ? DS.Colors.statusNotice : DS.Colors.statusAnomaly)
                            )
                            vpsMetricBox(
                                title: "IP 归属与纯净度",
                                main: rep.profile.map { "\($0.flagEmoji) \($0.countryCode)" } ?? (rep.isRunning ? "查询中…" : "—"),
                                sub: rep.blacklist.map { $0.hitCount == 0 ? "\($0.nativeness.badgeText) · 0 拉黑" : "命中 \($0.hitCount) 黑名单" } ?? "RDAP/RBL 核查中",
                                tint: (rep.blacklist?.hitCount ?? 0) == 0 ? DS.Colors.statusNormal : DS.Colors.statusAnomaly
                            )
                        }
                    }

                    // 实时 120Hz Canvas 双轨延迟与丢包心电图
                    VStack(alignment: .leading, spacing: 5) {
                        HStack {
                            Text("连续 20 轮物理直连延迟与丢包心电图（蓝线：真实 TCP 握手 · 橙虚线：ICMP Ping · 红柱：超时丢包）")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text(verbatim: "绑定网卡 \(rep.boundInterfaceBSD)")
                                .font(DS.Typography.monoCaption)
                                .foregroundStyle(.tertiary)
                        }

                        vpsLatencyWaveformCanvas(samples: rep.samples, totalRounds: rep.totalRounds)
                            .frame(height: 82)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                            .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control + 1, style: .continuous))
                    }

                    // 综合结论与去程骨干跳点明细
                    if !rep.verdictDetail.isEmpty {
                        HStack(alignment: .top, spacing: 8) {
                            DSStatusBadge(level: rep.level, customText: rep.gradeTitle)
                            Text(verbatim: rep.verdictDetail)
                                .font(DS.Typography.secondary)
                                .foregroundStyle(.primary.opacity(0.9))
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 0)
                        }
                        .padding(10)
                        .background(rep.level.color.opacity(0.10), in: RoundedRectangle(cornerRadius: DS.Radius.control + 1, style: .continuous))
                    }

                    if !rep.backboneHops.isEmpty {
                        VStack(alignment: .leading, spacing: 5) {
                            Text(verbatim: rep.detectedRouteSummary)
                                .font(.system(size: 11.5, weight: .bold))
                                .foregroundStyle(rep.hasPremiumBackbone ? DS.Colors.upload : .primary)

                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 6) {
                                    ForEach(rep.backboneHops.prefix(12)) { hop in
                                        VStack(alignment: .leading, spacing: 2) {
                                            HStack(spacing: 4) {
                                                Text(verbatim: "#\(hop.hopIndex)")
                                                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                                                    .foregroundStyle(.secondary)
                                                Text(verbatim: maskIP(hop.ip))
                                                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                                if let ms = hop.rttMs {
                                                    Text(String(format: "%.0fms", ms))
                                                        .font(.system(size: 9.5, design: .monospaced))
                                                        .foregroundStyle(.tertiary)
                                                }
                                            }
                                            Text(verbatim: hop.routeTag)
                                                .font(.system(size: 9.5, weight: hop.isPremiumBackbone ? .bold : .regular))
                                                .foregroundStyle(hop.isPremiumBackbone ? DS.Colors.upload : .secondary)
                                                .lineLimit(1)
                                        }
                                        .padding(.horizontal, 9)
                                        .padding(.vertical, 6)
                                        .background(
                                            (hop.isPremiumBackbone ? DS.Colors.upload.opacity(0.13) : DS.Colors.subtleFill(colorScheme)),
                                            in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
                                        )
                                        .overlay(
                                            RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
                                                .strokeBorder(hop.isPremiumBackbone ? DS.Colors.upload.opacity(0.42) : DS.Colors.cardBorder(colorScheme), lineWidth: 0.8)
                                        )
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        .onAppear {
            if ipInput.isEmpty && !rep.targetInput.isEmpty {
                ipInput = rep.targetInput
            }
        }
    }

    private func vpsMetricBox(title: String, main: String, sub: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Text(verbatim: main)
                .font(.system(size: 16, weight: .bold, design: .monospaced))
                .foregroundStyle(tint)
                .lineLimit(1)
            Text(verbatim: sub)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control + 1, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: DS.Radius.control + 1, style: .continuous)
                .strokeBorder(DS.Colors.cardBorder(colorScheme), lineWidth: 0.8)
        )
    }

    private func vpsLatencyWaveformCanvas(samples: [VPSStressSample], totalRounds: Int) -> some View {
        Canvas { ctx, size in
            let w = size.width
            let h = size.height
            let slots = max(totalRounds, max(samples.count, 2))
            let stepX = w / CGFloat(slots - 1)

            let allMs = samples.compactMap(\.tcpMs) + samples.compactMap(\.icmpMs)
            let maxMs = max(100.0, (allMs.max() ?? 200.0) * 1.18)

            // 网格参考横线
            for frac in [0.25, 0.65] {
                var grid = Path()
                let y = h * CGFloat(frac)
                grid.move(to: CGPoint(x: 0, y: y))
                grid.addLine(to: CGPoint(x: w, y: y))
                ctx.stroke(grid, with: .color(Color.primary.opacity(0.07)), lineWidth: 0.7)
            }

            // 标记丢包红柱
            for (idx, sp) in samples.enumerated() where sp.tcpMs == nil && sp.icmpMs == nil {
                let x = CGFloat(idx) * stepX
                let barRect = CGRect(x: max(0, x - 3), y: 4, width: 6, height: h - 8)
                ctx.fill(Path(roundedRect: barRect, cornerRadius: 2), with: .color(DS.Colors.statusAnomaly.opacity(0.45)))
            }

            // 橙色虚线：ICMP Ping
            var icmpPath = Path()
            var startedICMP = false
            for (idx, sp) in samples.enumerated() {
                guard let ms = sp.icmpMs else { continue }
                let x = CGFloat(idx) * stepX
                let y = h - 6 - CGFloat(min(1.0, ms / maxMs)) * (h - 12)
                if !startedICMP {
                    icmpPath.move(to: CGPoint(x: x, y: y))
                    startedICMP = true
                } else {
                    icmpPath.addLine(to: CGPoint(x: x, y: y))
                }
            }
            ctx.stroke(icmpPath, with: .color(DS.Colors.upload.opacity(0.78)), style: StrokeStyle(lineWidth: 1.4, dash: [4, 3]))

            // 蓝色实线 + 圆点：真实 TCP 握手
            var tcpPath = Path()
            var startedTCP = false
            for (idx, sp) in samples.enumerated() {
                guard let ms = sp.tcpMs else { continue }
                let x = CGFloat(idx) * stepX
                let y = h - 6 - CGFloat(min(1.0, ms / maxMs)) * (h - 12)
                if !startedTCP {
                    tcpPath.move(to: CGPoint(x: x, y: y))
                    startedTCP = true
                } else {
                    tcpPath.addLine(to: CGPoint(x: x, y: y))
                }
                let dot = CGRect(x: x - 2.5, y: y - 2.5, width: 5, height: 5)
                ctx.fill(Path(ellipseIn: dot), with: .color(DS.Colors.download))
            }
            ctx.stroke(tcpPath, with: .color(DS.Colors.download), style: StrokeStyle(lineWidth: 2.0, lineCap: .round, lineJoin: .round))
        }
    }
}
