import Darwin
import Foundation

struct SpeedTestResult: Equatable, Sendable {
    let timestamp: Date
    let interfaceName: String
    let bypassProxyDirect: Bool
    let testEndpoint: String
    let downloadMbps: Double
    let uploadMbps: Double
    let baseRTTMs: Double?
    let responsivenessRPM: Int
    let bufferbloatGrade: String
    let level: InsightLevel
    let adviceText: String

    var downloadBytesPerSec: Double { downloadMbps * 1_000_000.0 / 8.0 }
    var uploadBytesPerSec: Double { uploadMbps * 1_000_000.0 / 8.0 }
}

/// 基于 macOS 原生 `/usr/bin/networkQuality -c` 的零依赖带宽与 Bufferbloat（RPM 负载响应度）体检服务
@MainActor
final class SpeedTestService: ObservableObject {
    @Published private(set) var isRunning: Bool = false
    @Published private(set) var progressFraction: Double = 0
    @Published private(set) var latestResult: SpeedTestResult? = nil
    @Published private(set) var errorMessage: String? = nil
    @Published var bindPhysicalInterface: Bool = true

    private var runningProcess: Process? = nil
    private var runningPID: Int32 = 0
    private var progressTimer: Timer? = nil
    private var startedAt: Date = Date()
    private var runGeneration: UInt64 = 0
    private let maxDurationSec: Double = 12.0

    func startTest(preferredPhysicalBSD: String) {
        guard !isRunning else { return }
        runGeneration &+= 1
        let gen = runGeneration
        isRunning = true
        errorMessage = nil
        progressFraction = 0.06
        startedAt = Date()

        let useBound = bindPhysicalInterface && !preferredPhysicalBSD.isEmpty && preferredPhysicalBSD != "—"
        let boundBSD = useBound ? preferredPhysicalBSD : ""

        progressTimer?.invalidate()
        progressTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isRunning, self.runGeneration == gen else { return }
                let elapsed = Date().timeIntervalSince(self.startedAt)
                self.progressFraction = min(0.94, 0.06 + (elapsed / (self.maxDurationSec + 1.5)) * 0.88)
            }
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/networkQuality")
        var args = ["-c", "-M", "12"]
        if !boundBSD.isEmpty {
            args += ["-I", boundBSD]
        }
        proc.arguments = args

        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        self.runningProcess = proc
        self.runningPID = 0

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let outRead = outPipe.fileHandleForReading
            let errRead = errPipe.fileHandleForReading
            do {
                try proc.run()
            } catch {
                try? outRead.close()
                try? errRead.close()
                try? outPipe.fileHandleForWriting.close()
                try? errPipe.fileHandleForWriting.close()
                DispatchQueue.main.async {
                    guard let self, self.runGeneration == gen else { return }
                    self.finishWithError("无法启动系统测速服务")
                }
                return
            }

            let pid = proc.processIdentifier
            if pid > 0 {
                _ = setpgid(pid, pid)
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.runGeneration == gen else { return }
                    self.runningPID = pid
                }
            }

            final class PipeBuffer: @unchecked Sendable {
                var stdout = Data()
                var stderr = Data()
                var timedOut = false
                let lock = NSLock()
            }
            let buf = PipeBuffer()

            // 25s 硬超时看门狗：仅发送进程组信号令子进程退出并自然触发管道 EOF，绝不在并发 readToEnd() 期间提前 close 文件描述符（防 POSIX FD 复用误关竞态）
            let watchdog = DispatchWorkItem {
                buf.lock.lock()
                buf.timedOut = true
                buf.lock.unlock()
                if pid > 0 { _ = kill(-pid, SIGTERM) }
                if proc.isRunning { proc.terminate() }
                usleep(200_000)
                if pid > 0 {
                    _ = kill(-pid, SIGKILL)
                    _ = kill(pid, SIGKILL)
                }
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 25.0, execute: watchdog)

            // 并发读取 stdout 与 stderr，彻底消除双管道满缓冲死锁
            let group = DispatchGroup()
            group.enter()
            DispatchQueue.global(qos: .utility).async {
                let d = (try? outRead.readToEnd()) ?? Data()
                buf.lock.lock()
                buf.stdout = d
                buf.lock.unlock()
                group.leave()
            }
            group.enter()
            DispatchQueue.global(qos: .utility).async {
                let d = (try? errRead.readToEnd()) ?? Data()
                buf.lock.lock()
                buf.stderr = d
                buf.lock.unlock()
                group.leave()
            }

            group.wait()
            proc.waitUntilExit()
            watchdog.cancel()
            try? outRead.close()
            try? errRead.close()

            buf.lock.lock()
            let stdoutData = buf.stdout
            let stderrData = buf.stderr
            let didTimeout = buf.timedOut
            buf.lock.unlock()

            let exitCode = proc.terminationStatus
            let reason = proc.terminationReason

            DispatchQueue.main.async {
                guard let self, self.runGeneration == gen else { return }
                if didTimeout {
                    self.finishWithError("测速连接超时（>25 秒），请检查当前网络连通性或代理状态")
                    return
                }
                if reason == .uncaughtSignal || !self.isRunning {
                    self.cleanupState()
                    return
                }

                if exitCode == 0, let parsed = Self.parseJSONResult(data: stdoutData, fallbackBSD: boundBSD, bypassDirect: useBound) {
                    self.latestResult = parsed
                    self.errorMessage = nil
                    self.progressFraction = 1.0
                    self.cleanupState()
                } else {
                    let errStr = String(data: stderrData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let msg = errStr.isEmpty ? "测速未完成，请检查网络连接或暂时关闭代理后重试" : "测速失败：\(errStr.prefix(60))"
                    self.finishWithError(msg)
                }
            }
        }
    }

    func cancelTest() {
        guard isRunning else { return }
        runGeneration &+= 1
        let pid = runningPID > 0 ? runningPID : (runningProcess?.processIdentifier ?? 0)
        if pid > 0 {
            _ = kill(-pid, SIGTERM)
        }
        if let proc = runningProcess, proc.isRunning {
            proc.terminate()
        }
        cleanupState()
    }

    private func finishWithError(_ message: String) {
        errorMessage = message
        cleanupState()
    }

    private func cleanupState() {
        progressTimer?.invalidate()
        progressTimer = nil
        runningProcess = nil
        runningPID = 0
        isRunning = false
    }

    private nonisolated static func parseJSONResult(
        data: Data,
        fallbackBSD: String,
        bypassDirect: Bool
    ) -> SpeedTestResult? {
        guard let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }

        func num(_ key: String) -> Double? {
            if let d = dict[key] as? Double { return d }
            if let i = dict[key] as? Int { return Double(i) }
            if let n = dict[key] as? NSNumber { return n.doubleValue }
            return nil
        }

        let dlBps = num("dl_throughput") ?? 0
        let ulBps = num("ul_throughput") ?? 0
        guard dlBps > 0 || ulBps > 0 else { return nil }

        let dlMbps = dlBps / 1_000_000.0
        let ulMbps = ulBps / 1_000_000.0
        let baseRTT = num("base_rtt")
        let rpmVal = Int(round(num("responsiveness") ?? num("ul_responsiveness") ?? num("dl_responsiveness") ?? 0))
        let iface = (dict["interface_name"] as? String) ?? (fallbackBSD.isEmpty ? "默认路由" : fallbackBSD)
        let endpoint = ((dict["test_endpoint"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        let (grade, level, advice): (String, InsightLevel, String) = {
            if rpmVal >= 800 {
                return ("优秀 · 低延迟", .normal, "满载传输时延迟依然稳定，视频会议与游戏流畅")
            } else if rpmVal >= 300 {
                return ("良好 · 响应稳定", .normal, "高负载下延迟控制良好，日常通话与浏览顺畅")
            } else if rpmVal >= 120 {
                return ("一般 · 满载延迟上升", .notice, "带宽跑满时延迟有所上升，大文件上传可能轻微影响通话")
            } else if rpmVal > 0 {
                return ("较差 · 满载易卡顿", .anomaly, "高速上传或下载时延迟明显升高，建议开启路由器智能流控 (QoS)")
            } else {
                return ("测试完成", .normal, "已完成当前网络上下行带宽测试")
            }
        }()

        return SpeedTestResult(
            timestamp: Date(),
            interfaceName: iface,
            bypassProxyDirect: bypassDirect,
            testEndpoint: endpoint.isEmpty ? "mensura.cdn-apple.com" : endpoint,
            downloadMbps: dlMbps,
            uploadMbps: ulMbps,
            baseRTTMs: baseRTT,
            responsivenessRPM: rpmVal,
            bufferbloatGrade: grade,
            level: level,
            adviceText: advice
        )
    }
}
