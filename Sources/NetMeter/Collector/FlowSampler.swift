import Darwin
import Foundation

struct ProxyTargetHint: Sendable {
    var host: String
    var ip: String
    var upBytes: UInt64
    var downBytes: UInt64
}

struct ProxyClientSampleDelta: Sendable {
    var process: String
    var bundleId: String
    var path: String
    var remoteHintIP: String = ""
    var targetHints: [String: ProxyTargetHint] = [:]
    var upBytes: UInt64 = 0
    var downBytes: UInt64 = 0
}

struct RawWanDestinationDelta: Sendable {
    var remoteIP: String
    var process: String
    var bundleId: String
    var isProxyCore: Bool
    var wanUp: UInt64
    var wanDown: UInt64
}

struct FlowSampleOutput: Sendable {
    let now: Date
    let dt: TimeInterval
    let nettopAvailable: Bool
    var discoveredProxyPorts: [Int] = []
    var wanUpDelta: UInt64
    var wanDownDelta: UInt64
    var lanUpDelta: UInt64
    var lanDownDelta: UInt64
    var processRecords: [String: Database.ProcessDeltaRecord]
    var proxyClientDeltas: [String: ProxyClientSampleDelta]
    var wanDestinationDeltas: [RawWanDestinationDelta]
    let activeConnections: [ActiveConnection]
}

/// 常驻流式 nettop 帧缓冲器：有活跃流量时保持单一 `nettop -L 0 -s 2` CSV 管道长连接（零 2s fork/exec 风暴），按字节缓冲切分完整行防止多字节 UTF-8 截断，并分配单调递增帧序号
final class StreamingNettopSession: @unchecked Sendable {
    struct CompletedFrame: Sendable {
        let frameId: UInt64
        let capturedAt: Date
        let text: String
    }

    private let lock = NSLock()
    private var process: Process?
    private var pipe: Pipe?
    private var stdinPipe: Pipe?
    private var byteBuffer = Data()
    private var currentFrameLines: [String] = []
    private var nextFrameId: UInt64 = 1
    private var latestCompletedFrame: CompletedFrame?
    private var streamUnsupported: Bool = false
    private var streamSessionId: UInt64 = 0
    private var currentFrameStartedAt: Date = Date()
    private let sealQueue = DispatchQueue(label: "com.netmeter.flow.seal", qos: .utility)
    private var frameSealWorkItem: DispatchWorkItem?

    func invalidateLatestFrame() {
        lock.lock()
        frameSealWorkItem?.cancel()
        frameSealWorkItem = nil
        byteBuffer.removeAll(keepingCapacity: false)
        currentFrameLines.removeAll(keepingCapacity: false)
        latestCompletedFrame = nil
        lock.unlock()
    }

    func resetAfterDataClear() {
        stop()
        lock.lock()
        streamUnsupported = false
        lock.unlock()
    }

    func stop() {
        lock.lock()
        streamSessionId &+= 1
        frameSealWorkItem?.cancel()
        frameSealWorkItem = nil
        let proc = process
        let p = pipe
        let inP = stdinPipe
        process = nil
        pipe = nil
        stdinPipe = nil
        byteBuffer.removeAll(keepingCapacity: false)
        currentFrameLines.removeAll(keepingCapacity: false)
        latestCompletedFrame = nil
        lock.unlock()

        p?.fileHandleForReading.readabilityHandler = nil
        try? inP?.fileHandleForWriting.close()
        if let proc, proc.isRunning {
            let pid = proc.processIdentifier
            if pid > 0 { _ = kill(-pid, SIGTERM) }
            proc.terminate()
            if pid > 0 {
                _ = kill(-pid, SIGKILL)
                _ = kill(pid, SIGKILL)
            }
        }
        try? p?.fileHandleForReading.close()
    }

    func ensureRunningAndCheckUnreadFrame(afterFrameId: UInt64, maxAgeSeconds: TimeInterval = 12.0) -> (hasFrame: Bool, unsupported: Bool) {
        lock.lock()
        if streamUnsupported {
            lock.unlock()
            return (false, true)
        }
        let running = process?.isRunning == true
        let cached = latestCompletedFrame
        lock.unlock()

        if !running {
            startStream()
        }
        if let cached,
           cached.frameId > afterFrameId,
           Date().timeIntervalSince(cached.capturedAt) <= maxAgeSeconds {
            return (true, false)
        }
        return (false, debugIsUnsupported())
    }

    func fetchFreshFrame(afterFrameId: UInt64, maxAgeSeconds: TimeInterval = 12.0) -> CompletedFrame? {
        lock.lock()
        if streamUnsupported {
            lock.unlock()
            return nil
        }
        let running = process?.isRunning == true
        let cached = latestCompletedFrame
        lock.unlock()

        if !running {
            startStream()
        }
        if let cached,
           cached.frameId > afterFrameId,
           Date().timeIntervalSince(cached.capturedAt) <= maxAgeSeconds {
            return cached
        }
        return nil
    }

    private func sealCurrentFrameLocked() {
        guard !currentFrameLines.isEmpty else { return }
        let fid = nextFrameId
        nextFrameId &+= 1
        latestCompletedFrame = CompletedFrame(
            frameId: fid,
            capturedAt: currentFrameStartedAt,
            text: currentFrameLines.joined(separator: "\n")
        )
        currentFrameLines.removeAll(keepingCapacity: true)
    }

    private func scheduleIdleSealLocked(sessionId: UInt64, delaySeconds: TimeInterval = 0.05) {
        frameSealWorkItem?.cancel()
        guard !currentFrameLines.isEmpty && byteBuffer.isEmpty else {
            frameSealWorkItem = nil
            return
        }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.lock.lock()
            defer { self.lock.unlock() }
            guard self.streamSessionId == sessionId,
                  !self.currentFrameLines.isEmpty,
                  self.byteBuffer.isEmpty else { return }
            self.sealCurrentFrameLocked()
            self.frameSealWorkItem = nil
        }
        frameSealWorkItem = work
        sealQueue.asyncAfter(deadline: .now() + delaySeconds, execute: work)
    }

    private func startStream() {
        lock.lock()
        if process?.isRunning == true || streamUnsupported {
            lock.unlock()
            return
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/nettop")
        p.arguments = ["-c", "-L", "0", "-s", "3", "-x", "-n", "-J", "interface,state,bytes_in,bytes_out"]
        let outPipe = Pipe()
        // 关键：macOS nettop -L 0 在休眠间隔内会监听 STDIN_FILENO 交互按键；若绑定 /dev/null 会因立即返回 EOF 而陷入 130% CPU 忙等死循环！
        // 绑定保持写端存活的静默 Pipe() 可使 nettop 在采样间隔内真正进入内核阻塞休眠（CPU < 1%）！
        let inPipe = Pipe()
        p.standardOutput = outPipe
        p.standardError = FileHandle.nullDevice
        p.standardInput = inPipe

        do {
            try p.run()
        } catch {
            streamUnsupported = true
            lock.unlock()
            try? outPipe.fileHandleForReading.close()
            try? outPipe.fileHandleForWriting.close()
            try? inPipe.fileHandleForReading.close()
            try? inPipe.fileHandleForWriting.close()
            return
        }
        try? outPipe.fileHandleForWriting.close()
        try? inPipe.fileHandleForReading.close()

        let pid = p.processIdentifier
        if pid > 0 {
            _ = setpgid(pid, pid)
        }

        streamSessionId &+= 1
        let sessionId = streamSessionId
        process = p
        pipe = outPipe
        stdinPipe = inPipe
        byteBuffer.removeAll(keepingCapacity: true)
        currentFrameLines.removeAll(keepingCapacity: true)
        currentFrameStartedAt = Date()
        lock.unlock()

        outPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard let self else { return }
            if data.isEmpty {
                handle.readabilityHandler = nil
                self.lock.lock()
                // 会话代数校验：防止已停止旧 nettop 句柄迟到的 EOF 回调污染新启动会话的状态
                guard self.streamSessionId == sessionId else {
                    self.lock.unlock()
                    return
                }
                self.frameSealWorkItem?.cancel()
                self.frameSealWorkItem = nil
                if !self.currentFrameLines.isEmpty {
                    self.sealCurrentFrameLocked()
                }
                if self.latestCompletedFrame == nil {
                    // 沙箱或受限环境下 nettop 立即退出（如 NStatManagerCreate failed），标记回退避免反复重启
                    self.streamUnsupported = true
                }
                let oldIn = self.stdinPipe
                self.process = nil
                self.pipe = nil
                self.stdinPipe = nil
                self.byteBuffer.removeAll(keepingCapacity: false)
                self.currentFrameLines.removeAll(keepingCapacity: false)
                self.lock.unlock()
                try? oldIn?.fileHandleForWriting.close()
                return
            }
            self.consumeData(data, sessionId: sessionId)
        }
    }

    /// 仅供单元测试验证会话隔离与 50ms 即时封口逻辑
    func debugBeginSyntheticSession() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        streamUnsupported = false
        streamSessionId &+= 1
        byteBuffer.removeAll(keepingCapacity: true)
        currentFrameLines.removeAll(keepingCapacity: true)
        currentFrameStartedAt = Date()
        return streamSessionId
    }

    func debugFeedData(_ data: Data, sessionId: UInt64, idleSealDelay: TimeInterval = 0.03) {
        consumeData(data, sessionId: sessionId, idleSealDelay: idleSealDelay)
    }

    func debugFeedEOF(sessionId: UInt64) {
        lock.lock()
        guard streamSessionId == sessionId else {
            lock.unlock()
            return
        }
        frameSealWorkItem?.cancel()
        frameSealWorkItem = nil
        if !currentFrameLines.isEmpty {
            sealCurrentFrameLocked()
        }
        if latestCompletedFrame == nil {
            streamUnsupported = true
        }
        process = nil
        pipe = nil
        byteBuffer.removeAll(keepingCapacity: false)
        currentFrameLines.removeAll(keepingCapacity: false)
        lock.unlock()
    }

    func debugLatestCompletedFrame() -> CompletedFrame? {
        lock.lock()
        defer { lock.unlock() }
        return latestCompletedFrame
    }

    func debugIsUnsupported() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return streamUnsupported
    }

    private func consumeData(_ data: Data, sessionId: UInt64, idleSealDelay: TimeInterval = 0.05) {
        lock.lock()
        defer { lock.unlock() }
        guard streamSessionId == sessionId else { return }
        if byteBuffer.count + data.count > 8 * 1024 * 1024 {
            byteBuffer.removeAll(keepingCapacity: true)
            currentFrameLines.removeAll(keepingCapacity: true)
        }
        byteBuffer.append(data)

        // O(N) 单遍游标扫描：绝不在循环内逐行 removeSubrange 触发整块百万字节缓冲 memmove！
        var cursor = byteBuffer.startIndex
        while cursor < byteBuffer.endIndex,
              let nlIdx = byteBuffer[cursor...].firstIndex(of: 0x0A) {
            var lineEnd = nlIdx
            if lineEnd > cursor && byteBuffer[byteBuffer.index(before: lineEnd)] == 0x0D {
                lineEnd = byteBuffer.index(before: lineEnd)
            }
            if lineEnd > cursor {
                let line = String(decoding: byteBuffer[cursor..<lineEnd], as: UTF8.self)
                if !line.isEmpty {
                    if line.contains("bytes_in") && line.contains("bytes_out") {
                        if !currentFrameLines.isEmpty {
                            sealCurrentFrameLocked()
                        }
                        currentFrameStartedAt = Date()
                        currentFrameLines.append(line)
                    } else if !currentFrameLines.isEmpty {
                        currentFrameLines.append(line)
                    }
                }
            }
            cursor = byteBuffer.index(after: nlIdx)
        }
        if cursor > byteBuffer.startIndex {
            byteBuffer.removeSubrange(byteBuffer.startIndex..<cursor)
        }
        // nettop -c -L 0 -s 3 刷出整帧后静默休眠 3 秒：50ms 无新字节即按真实起始时间封口
        scheduleIdleSealLocked(sessionId: sessionId, delaySeconds: idleSealDelay)
    }
}

/// 逐连接 nettop 采样器（采集物理网卡/桥接网卡连接、经代理客户端连接及 A4 公网远端去向增量）
final class FlowSampler: @unchecked Sendable {
    private let streamSession = StreamingNettopSession()
    private struct ConnSnapshot {
        let procToken: String
        let rawName: String
        let pid: Int32?
        let iface: String
        let flow: String
        let state: String
        var bytesIn: UInt64
        var bytesOut: UInt64
    }

    private struct SeenEntry {
        var bytesIn: UInt64
        var bytesOut: UInt64
        var lastSeenTs: TimeInterval
    }

    private struct MihomoLiveConnMeta {
        let id: String
        let proto: String
        let sourceIP: String
        let sourcePort: String
        let host: String
        let realDstIP: String
        let rawDstIP: String
        let dstPort: String
        let process: String
        let processPath: String
        let chain: String
        let upBytes: UInt64
        let downBytes: UInt64
    }

    private var seenHistory: [String: SeenEntry] = [:]
    private var proxyClientHistory: [String: SeenEntry] = [:]
    private var mihomoConnHistory: [String: SeenEntry] = [:]
    private var lastMihomoFetchTs: TimeInterval = 0
    private var cachedMihomoBySrcPort: [String: MihomoLiveConnMeta] = [:]
    private var cachedMihomoAll: [MihomoLiveConnMeta] = []
    private var discoveredProxyPorts: Set<String> = ProxyDetector.defaultProxyPorts
    private var isBaselineEstablished = false
    private var lastConsumedFrameId: UInt64 = 0
    private var lastSampleCapturedAt: Date = .distantPast
    private var hasCapturedOnce: Bool = false
    private var consecutiveFailures: Int = 0
    private var lastFailureAttemptAt: Date = .distantPast
    private(set) var nettopAvailable = true
    private var cachedHeaderLine: String = ""
    private var cachedHeaderIndices: (name: Int, iface: Int, state: Int, bytesIn: Int, bytesOut: Int) = (0, 1, 2, 3, 4)

    var currentProxyPorts: [Int] {
        discoveredProxyPorts.compactMap { Int($0) }.sorted()
    }

    deinit {
        streamSession.stop()
    }

    func suspendStreaming() {
        streamSession.invalidateLatestFrame()
        streamSession.stop()
    }

    func resetBaseline() {
        streamSession.resetAfterDataClear()
        seenHistory.removeAll()
        proxyClientHistory.removeAll()
        mihomoConnHistory.removeAll()
        cachedMihomoBySrcPort.removeAll()
        cachedMihomoAll.removeAll()
        lastMihomoFetchTs = 0
        lastConsumedFrameId = 0
        isBaselineEstablished = false
        hasCapturedOnce = false
        lastSampleCapturedAt = .distantPast
        consecutiveFailures = 0
        lastFailureAttemptAt = .distantPast
    }

    private func pollMihomoConnectionsIfNeeded(nowTs: TimeInterval, force: Bool = false) -> (byPort: [String: MihomoLiveConnMeta], all: [MihomoLiveConnMeta]) {
        if !force && (nowTs - lastMihomoFetchTs) < 1.8 {
            return (cachedMihomoBySrcPort, cachedMihomoAll)
        }
        lastMihomoFetchTs = nowTs
        guard let desc = MihomoControllerClient.discoverRuntime(),
              let resp = MihomoControllerClient.requestController(
                  descriptor: desc,
                  method: "GET",
                  path: "/connections",
                  timeoutMs: 280
              ),
              resp.statusCode == 200,
              let root = try? JSONSerialization.jsonObject(with: resp.body) as? [String: Any],
              let list = root["connections"] as? [[String: Any]] else {
            cachedMihomoBySrcPort = [:]
            cachedMihomoAll = []
            return ([:], [])
        }

        var byPort: [String: MihomoLiveConnMeta] = [:]
        var allItems: [MihomoLiveConnMeta] = []
        byPort.reserveCapacity(list.count)
        allItems.reserveCapacity(list.count)

        for item in list {
            guard let id = item["id"] as? String,
                  let meta = item["metadata"] as? [String: Any] else { continue }
            let srcPort = ((meta["sourcePort"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let srcIP = ((meta["sourceIP"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let dstPort = ((meta["destinationPort"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let dstIP = ((meta["destinationIP"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let remoteDst = ((meta["remoteDestination"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let sniffHost = ((meta["sniffHost"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let rawHost = ((meta["host"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let ruleType = ((item["rule"] as? String) ?? "").uppercased()
            let rulePayload = ((item["rulePayload"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

            var bestHost = !sniffHost.isEmpty ? sniffHost : rawHost
            if bestHost.isEmpty && (ruleType == "DOMAIN" || ruleType == "DOMAIN-SUFFIX") && rulePayload.contains(".") {
                bestHost = rulePayload
            }

            let realDst: String = {
                if !remoteDst.isEmpty && !LANClassifier.isFakeIP(remoteDst) && (remoteDst.contains(".") || remoteDst.contains(":")) && !remoteDst.hasPrefix("127.") {
                    // 仅当 remoteDestination 是合法 IP 字面量时作为 IP 使用；若为域名则补充给 bestHost
                    var v4 = in_addr()
                    var v6 = in6_addr()
                    if inet_pton(AF_INET, remoteDst, &v4) == 1 || inet_pton(AF_INET6, remoteDst, &v6) == 1 {
                        return remoteDst
                    } else if bestHost.isEmpty {
                        bestHost = remoteDst
                    }
                }
                if !dstIP.isEmpty && !LANClassifier.isFakeIP(dstIP) && !dstIP.hasPrefix("127.") {
                    return dstIP
                }
                return ""
            }()

            let procPath = ((meta["processPath"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            var procName = ((meta["process"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if procName.isEmpty && !procPath.isEmpty {
                procName = (procPath as NSString).lastPathComponent
            }

            let chains = (item["chains"] as? [String]) ?? []
            let leafChain = chains.first(where: { !$0.isEmpty }) ?? ""
            let upVal: UInt64 = {
                if let n = item["upload"] as? NSNumber { return n.uint64Value }
                return 0
            }()
            let downVal: UInt64 = {
                if let n = item["download"] as? NSNumber { return n.uint64Value }
                return 0
            }()
            let netProto = ((meta["network"] as? String) ?? "tcp").uppercased()

            let parsedMeta = MihomoLiveConnMeta(
                id: id,
                proto: netProto,
                sourceIP: srcIP,
                sourcePort: srcPort,
                host: bestHost,
                realDstIP: realDst,
                rawDstIP: dstIP,
                dstPort: dstPort,
                process: procName,
                processPath: procPath,
                chain: leafChain,
                upBytes: upVal,
                downBytes: downVal
            )
            allItems.append(parsedMeta)
            if !srcPort.isEmpty {
                byPort[srcPort] = parsedMeta
            }
        }

        cachedMihomoBySrcPort = byPort
        cachedMihomoAll = allItems
        return (byPort, allItems)
    }

    /// 预热常驻流并检查是否已有新帧可读（或流不可用需走单次兜底），杜绝因定时节拍快于 nettop -s 3 而每两秒派生新的冷启动 nettop 进程！
    func prepareOrHasReadySample() -> Bool {
        let st = streamSession.ensureRunningAndCheckUnreadFrame(afterFrameId: lastConsumedFrameId)
        return st.hasFrame || st.unsupported
    }

    func establishInitialBaseline(customRules: [CIDRRule]) {
        // 启动常驻流并最多等待 1.8 秒接住首帧，避免冷启动时同时拉起两个 nettop 进程抢占 CPU
        for _ in 0..<18 {
            let st = streamSession.ensureRunningAndCheckUnreadFrame(afterFrameId: lastConsumedFrameId)
            if st.hasFrame || st.unsupported { break }
            usleep(100_000)
        }
        _ = sample(customRules: customRules, maxNewConnUpBudget: 0, maxNewConnDownBudget: 0)
    }

    func sample(
        customRules: [CIDRRule],
        maxNewConnUpBudget: UInt64,
        maxNewConnDownBudget: UInt64
    ) -> FlowSampleOutput {
        autoreleasepool {
            sampleImpl(
                customRules: customRules,
                maxNewConnUpBudget: maxNewConnUpBudget,
                maxNewConnDownBudget: maxNewConnDownBudget
            )
        }
    }

    private func sampleImpl(
        customRules: [CIDRRule],
        maxNewConnUpBudget: UInt64,
        maxNewConnDownBudget: UInt64
    ) -> FlowSampleOutput {
        let requestNow = Date()
        let fallbackDt = hasCapturedOnce ? max(0.2, requestNow.timeIntervalSince(lastSampleCapturedAt)) : 2.0

        // 当 nettop 不可用（如沙箱受限 NStatManagerCreate failed 连续失败 ≥ 2 次）时，启用 15 秒退避冷却避免每 2s 派生无效子进程
        if !nettopAvailable && consecutiveFailures >= 2 && requestNow.timeIntervalSince(lastFailureAttemptAt) < 15.0 {
            return FlowSampleOutput(
                now: requestNow,
                dt: fallbackDt,
                nettopAvailable: false,
                discoveredProxyPorts: currentProxyPorts,
                wanUpDelta: 0,
                wanDownDelta: 0,
                lanUpDelta: 0,
                lanDownDelta: 0,
                processRecords: [:],
                proxyClientDeltas: [:],
                wanDestinationDeltas: [],
                activeConnections: []
            )
        }

        // 优先消费常驻流新帧；仅当系统环境明确不支持常驻流（streamUnsupported）时才走单次 -L 1 兜底，彻底杜绝双 nettop 并发冷启动风暴！
        var frameCapturedAt: Date = requestNow
        var rawText: String? = nil

        if let streamed = streamSession.fetchFreshFrame(afterFrameId: lastConsumedFrameId, maxAgeSeconds: 12.0) {
            lastConsumedFrameId = streamed.frameId
            if !hasCapturedOnce || streamed.capturedAt > lastSampleCapturedAt {
                rawText = streamed.text
                frameCapturedAt = streamed.capturedAt
            }
        } else if streamSession.debugIsUnsupported() {
            if let out = SafeProcessRunner.run(
                executable: "/usr/bin/nettop",
                arguments: ["-c", "-L", "1", "-x", "-n", "-J", "interface,state,bytes_in,bytes_out"],
                timeout: 6.0
            ), !out.timedOut, out.status == 0, !out.stdout.isEmpty {
                rawText = String(decoding: out.stdout, as: UTF8.self)
                frameCapturedAt = Date()
            }
        } else {
            // 常驻流仍在采集下一帧中：直接返回零增量空操作，等待流缓冲就绪，绝不额外 fork 新进程！
            return FlowSampleOutput(
                now: requestNow,
                dt: fallbackDt,
                nettopAvailable: true,
                discoveredProxyPorts: currentProxyPorts,
                wanUpDelta: 0,
                wanDownDelta: 0,
                lanUpDelta: 0,
                lanDownDelta: 0,
                processRecords: [:],
                proxyClientDeltas: [:],
                wanDestinationDeltas: [],
                activeConnections: []
            )
        }

        guard let text = rawText else {
            nettopAvailable = false
            consecutiveFailures += 1
            lastFailureAttemptAt = requestNow
            streamSession.stop()
            return FlowSampleOutput(
                now: requestNow,
                dt: fallbackDt,
                nettopAvailable: false,
                discoveredProxyPorts: currentProxyPorts,
                wanUpDelta: 0,
                wanDownDelta: 0,
                lanUpDelta: 0,
                lanDownDelta: 0,
                processRecords: [:],
                proxyClientDeltas: [:],
                wanDestinationDeltas: [],
                activeConnections: []
            )
        }

        let lines = text.split(whereSeparator: \.isNewline)
        guard let firstLine = lines.first,
              firstLine.contains("bytes_in") && firstLine.contains("bytes_out") else {
            // 严防 nettop 以退出码 0 输出空 stdout（如 stderr 打印 NStatManagerCreate failed）被误判为可用
            nettopAvailable = false
            consecutiveFailures += 1
            lastFailureAttemptAt = requestNow
            streamSession.stop()
            return FlowSampleOutput(
                now: requestNow,
                dt: fallbackDt,
                nettopAvailable: false,
                discoveredProxyPorts: currentProxyPorts,
                wanUpDelta: 0,
                wanDownDelta: 0,
                lanUpDelta: 0,
                lanDownDelta: 0,
                processRecords: [:],
                proxyClientDeltas: [:],
                wanDestinationDeltas: [],
                activeConnections: []
            )
        }

        nettopAvailable = true
        consecutiveFailures = 0

        if hasCapturedOnce && frameCapturedAt <= lastSampleCapturedAt {
            return FlowSampleOutput(
                now: requestNow,
                dt: fallbackDt,
                nettopAvailable: true,
                discoveredProxyPorts: currentProxyPorts,
                wanUpDelta: 0,
                wanDownDelta: 0,
                lanUpDelta: 0,
                lanDownDelta: 0,
                processRecords: [:],
                proxyClientDeltas: [:],
                wanDestinationDeltas: [],
                activeConnections: []
            )
        }

        let dt = hasCapturedOnce ? max(0.2, frameCapturedAt.timeIntervalSince(lastSampleCapturedAt)) : 2.0
        let now = frameCapturedAt
        let nowTs = now.timeIntervalSince1970

        let nameCol: Int
        let ifaceCol: Int
        let stateCol: Int
        let inCol: Int
        let outCol: Int
        if firstLine == cachedHeaderLine {
            nameCol = cachedHeaderIndices.name
            ifaceCol = cachedHeaderIndices.iface
            stateCol = cachedHeaderIndices.state
            inCol = cachedHeaderIndices.bytesIn
            outCol = cachedHeaderIndices.bytesOut
        } else {
            let headerCols = firstLine.split(separator: ",", omittingEmptySubsequences: false).map {
                $0.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            nameCol = (headerCols.first == "time") ? 1 : 0
            ifaceCol = headerCols.firstIndex(of: "interface") ?? (nameCol + 1)
            stateCol = headerCols.firstIndex(of: "state") ?? (nameCol + 2)
            inCol = headerCols.firstIndex(of: "bytes_in") ?? (nameCol + 3)
            outCol = headerCols.firstIndex(of: "bytes_out") ?? (nameCol + 4)
            cachedHeaderLine = String(firstLine)
            cachedHeaderIndices = (nameCol, ifaceCol, stateCol, inCol, outCol)
        }
        let minCols = max(nameCol, ifaceCol, stateCol, inCol, outCol) + 1

        var physicalMap: [String: ConnSnapshot] = [:]
        var rawCandidateProxyFlows: [ConnSnapshot] = []
        var hasAnyProxyCore = false
        var hasProxyCoreWanOrUtun = false
        var curProcToken = ""
        var curRawName = ""
        var curPid: Int32? = nil
        var fieldBuffer: [Substring] = []
        fieldBuffer.reserveCapacity(8)

        @inline(__always)
        func trimASCII(_ sub: Substring) -> Substring {
            var s = sub.startIndex
            var e = sub.endIndex
            while s < e && (sub[s] == " " || sub[s] == "\t" || sub[s] == "\r") {
                s = sub.index(after: s)
            }
            while e > s {
                let prev = sub.index(before: e)
                if sub[prev] == " " || sub[prev] == "\t" || sub[prev] == "\r" {
                    e = prev
                } else {
                    break
                }
            }
            return sub[s..<e]
        }

        for line in lines.dropFirst() {
            fieldBuffer.removeAll(keepingCapacity: true)
            var segStart = line.startIndex
            var idx = segStart
            while idx < line.endIndex {
                if line[idx] == "," {
                    fieldBuffer.append(trimASCII(line[segStart..<idx]))
                    segStart = line.index(after: idx)
                    if fieldBuffer.count >= minCols { break }
                }
                idx = line.index(after: idx)
            }
            if fieldBuffer.count < minCols && segStart <= line.endIndex {
                let tailEnd = line[segStart...].firstIndex(of: ",") ?? line.endIndex
                fieldBuffer.append(trimASCII(line[segStart..<tailEnd]))
            }
            guard fieldBuffer.count >= minCols, !fieldBuffer[nameCol].isEmpty else { continue }
            let firstSub = fieldBuffer[nameCol]

            if firstSub.range(of: "<->") != nil {
                guard !curProcToken.isEmpty else { continue }
                let ifaceSub = fieldBuffer[ifaceCol]
                guard let bIn = UInt64(fieldBuffer[inCol]), let bOut = UInt64(fieldBuffer[outCol]) else { continue }
                let stateSub = fieldBuffer[stateCol]
                let iface = String(ifaceSub)
                let isCountedPhysical = Counters.isCounted(iface)
                let isBridgeIface = iface.hasPrefix("bridge")

                if isCountedPhysical || isBridgeIface {
                    if isCountedPhysical && ProxyDetector.isProxyCore(curRawName) {
                        hasAnyProxyCore = true
                        hasProxyCoreWanOrUtun = true
                    }
                    let firstCol = String(firstSub)
                    let key = "\(curProcToken)|\(iface)|\(firstCol)"
                    if var existing = physicalMap[key] {
                        existing.bytesIn &+= bIn
                        existing.bytesOut &+= bOut
                        physicalMap[key] = existing
                    } else {
                        physicalMap[key] = ConnSnapshot(
                            procToken: curProcToken,
                            rawName: curRawName,
                            pid: curPid,
                            iface: iface,
                            flow: firstCol,
                            state: String(stateSub),
                            bytesIn: bIn,
                            bytesOut: bOut
                        )
                    }
                } else if ProxyDetector.isProxyCore(curRawName), ifaceSub == "lo0" || ifaceSub.isEmpty || ifaceSub.hasPrefix("utun") {
                    hasAnyProxyCore = true
                    if ifaceSub.hasPrefix("utun") {
                        hasProxyCoreWanOrUtun = true
                    }
                    if (ifaceSub == "lo0" || ifaceSub.isEmpty),
                       discoveredProxyPorts.count < 32,
                       stateSub.lowercased().hasPrefix("listen"),
                       let parsed = LANClassifier.parseFlow(String(firstSub)),
                       !parsed.localPort.isEmpty, parsed.localPort != "*",
                       let pNum = Int(parsed.localPort), pNum >= 1024 && pNum < 49152 {
                        discoveredProxyPorts.insert(parsed.localPort)
                    }
                } else if !ProxyDetector.isProxyCore(curRawName) && !ProxyDetector.isProxyControllerGUI(curRawName) {
                    if ifaceSub.hasPrefix("utun") || ifaceSub == "lo0" {
                        rawCandidateProxyFlows.append(ConnSnapshot(
                            procToken: curProcToken,
                            rawName: curRawName,
                            pid: curPid,
                            iface: iface,
                            flow: String(firstSub),
                            state: String(stateSub),
                            bytesIn: bIn,
                            bytesOut: bOut
                        ))
                    }
                }
            } else {
                let firstCol = String(firstSub)
                curProcToken = firstCol
                let split = AppResolver.splitNettopProcess(firstCol)
                curRawName = split.rawName
                curPid = split.pid
            }
        }

        var wanUpTotal: UInt64 = 0
        var wanDownTotal: UInt64 = 0
        var lanUpTotal: UInt64 = 0
        var lanDownTotal: UInt64 = 0
        var procRecords: [String: Database.ProcessDeltaRecord] = [:]
        var wanDestDeltas: [RawWanDestinationDelta] = []
        var activeList: [ActiveConnection] = []
        activeList.reserveCapacity(physicalMap.count)

        let allowedNewIn = maxNewConnDownBudget &+ 4096
        let allowedNewOut = maxNewConnUpBudget &+ 4096

        for (key, snap) in physicalMap {
            let prev = seenHistory[key]
            let dIn: UInt64
            let dOut: UInt64

            if isBaselineEstablished {
                if let prev {
                    dIn = snap.bytesIn >= prev.bytesIn ? (snap.bytesIn - prev.bytesIn) : 0
                    dOut = snap.bytesOut >= prev.bytesOut ? (snap.bytesOut - prev.bytesOut) : 0
                } else {
                    let isWildcard = snap.flow.contains("*:*") || snap.flow.contains("*.*") || snap.flow.hasSuffix("*")
                    if isWildcard {
                        dIn = 0
                        dOut = 0
                    } else {
                        dIn = snap.bytesIn <= allowedNewIn ? snap.bytesIn : 0
                        dOut = snap.bytesOut <= allowedNewOut ? snap.bytesOut : 0
                    }
                }
            } else {
                dIn = 0
                dOut = 0
            }

            seenHistory[key] = SeenEntry(bytesIn: snap.bytesIn, bytesOut: snap.bytesOut, lastSeenTs: nowTs)

            // 若流字符串异常无法解析，直接忽略而不盲目归入公网 WAN
            guard let parsed = LANClassifier.parseFlow(snap.flow) else { continue }
            let isLanFlow = LANClassifier.isLAN(
                parsed: parsed,
                processName: snap.rawName,
                interfaceName: snap.iface,
                customRules: customRules
            )
            let resolved = AppResolver.shared.resolve(rawName: snap.rawName, pid: snap.pid)

            if isBaselineEstablished && (dIn > 0 || dOut > 0) {
                var rec = procRecords[snap.rawName] ?? Database.ProcessDeltaRecord(
                    process: snap.rawName,
                    bundleId: resolved.bundleId,
                    path: resolved.path
                )
                if rec.bundleId.isEmpty && !resolved.bundleId.isEmpty { rec.bundleId = resolved.bundleId }
                if rec.path.isEmpty && !resolved.path.isEmpty { rec.path = resolved.path }

                if isLanFlow {
                    rec.lanUp &+= dOut
                    rec.lanDown &+= dIn
                    lanUpTotal &+= dOut
                    lanDownTotal &+= dIn
                } else {
                    rec.wanUp &+= dOut
                    rec.wanDown &+= dIn
                    wanUpTotal &+= dOut
                    wanDownTotal &+= dIn

                    if !parsed.remoteAddress.isEmpty && parsed.remoteAddress != "*" {
                        wanDestDeltas.append(RawWanDestinationDelta(
                            remoteIP: parsed.remoteAddress,
                            process: snap.rawName,
                            bundleId: resolved.bundleId,
                            isProxyCore: ProxyDetector.isProxyCore(snap.rawName),
                            wanUp: dOut,
                            wanDown: dIn
                        ))
                    }
                }
                procRecords[snap.rawName] = rec
            }

            if !parsed.isWildcard || snap.bytesIn > 0 || snap.bytesOut > 0 {
                let connUpRate = isBaselineEstablished ? (Double(dOut) / dt) : 0
                let connDownRate = isBaselineEstablished ? (Double(dIn) / dt) : 0
                activeList.append(ActiveConnection(
                    id: key,
                    process: snap.rawName,
                    pid: snap.pid,
                    displayName: resolved.displayName,
                    bundleId: resolved.bundleId,
                    path: resolved.path,
                    interfaceName: snap.iface,
                    proto: parsed.proto,
                    localEndpoint: parsed.localEndpoint,
                    localPort: parsed.localPort,
                    remoteAddress: parsed.remoteAddress,
                    remotePort: parsed.remotePort,
                    state: snap.state,
                    isLAN: isLanFlow,
                    upRate: connUpRate,
                    downRate: connDownRate,
                    totalBytesOut: snap.bytesOut,
                    totalBytesIn: snap.bytesIn
                ))
            }
        }

        var proxyFlowMap: [String: (snap: ConnSnapshot, remoteIP: String)] = [:]
        for snap in rawCandidateProxyFlows {
            guard let parsed = LANClassifier.parseFlow(snap.flow), !parsed.isWildcard else { continue }
            // 严格排除本端或对端命中 Tailscale / ZeroTier 等组网地址（100.64.0.0/10, fd7a:115c:a1e0::/48，含 Exit Node），绝不混入代理池
            if LANClassifier.isOverlayOrCGNAT(parsed.remoteAddress, isV6: parsed.isIPv6)
                || LANClassifier.isOverlayOrCGNAT(parsed.localEndpoint, isV6: parsed.isIPv6) {
                continue
            }
            var isProxyClient = false
            var realPublicHint = ""
            if snap.iface.hasPrefix("utun") {
                let isFakeRemote = LANClassifier.isFakeIP(parsed.remoteAddress, isV6: parsed.isIPv6)
                let isFakeLocal = LANClassifier.isFakeIP(parsed.localEndpoint, isV6: parsed.isIPv6)
                let isTunSubnet = !parsed.isIPv6 && (parsed.localEndpoint.hasPrefix("172.19.") || parsed.remoteAddress.hasPrefix("172.19."))
                let hasTunProxyHint = isFakeRemote || isFakeLocal || isTunSubnet
                guard hasProxyCoreWanOrUtun || hasTunProxyHint else { continue }

                if isFakeRemote || !LANClassifier.isLAN(
                    parsed: parsed,
                    processName: snap.rawName,
                    interfaceName: snap.iface,
                    customRules: customRules
                ) {
                    isProxyClient = true
                    if !isFakeRemote && !parsed.remoteAddress.hasPrefix("172.19.") {
                        realPublicHint = parsed.remoteAddress
                    }
                }
            } else if snap.iface == "lo0" {
                if hasAnyProxyCore && discoveredProxyPorts.contains(parsed.remotePort) && !discoveredProxyPorts.contains(parsed.localPort) {
                    isProxyClient = true
                }
            }
            guard isProxyClient else { continue }

            let pKey = "\(snap.procToken)|\(snap.iface)|\(snap.flow)"
            if var ex = proxyFlowMap[pKey] {
                ex.snap.bytesIn &+= snap.bytesIn
                ex.snap.bytesOut &+= snap.bytesOut
                proxyFlowMap[pKey] = ex
            } else {
                proxyFlowMap[pKey] = (snap, realPublicHint)
            }
        }

        var proxyClientDeltas: [String: ProxyClientSampleDelta] = [:]
        let allowedProxyIn = (maxNewConnDownBudget &* 2) &+ 65_536
        let allowedProxyOut = (maxNewConnUpBudget &* 2) &+ 65_536

        let mihomoSnap = (hasAnyProxyCore || !proxyFlowMap.isEmpty)
            ? pollMihomoConnectionsIfNeeded(nowTs: nowTs)
            : (byPort: [:], all: [])
        var matchedMihomoIDs = Set<String>()

        for (pKey, pair) in proxyFlowMap {
            let snap = pair.snap
            let prev = proxyClientHistory[pKey]
            let dIn: UInt64
            let dOut: UInt64
            if isBaselineEstablished {
                if let prev {
                    dIn = snap.bytesIn >= prev.bytesIn ? (snap.bytesIn - prev.bytesIn) : 0
                    dOut = snap.bytesOut >= prev.bytesOut ? (snap.bytesOut - prev.bytesOut) : 0
                } else {
                    dIn = snap.bytesIn <= allowedProxyIn ? snap.bytesIn : 0
                    dOut = snap.bytesOut <= allowedProxyOut ? snap.bytesOut : 0
                }
            } else {
                dIn = 0
                dOut = 0
            }
            proxyClientHistory[pKey] = SeenEntry(bytesIn: snap.bytesIn, bytesOut: snap.bytesOut, lastSeenTs: nowTs)

            let resolved = AppResolver.shared.resolve(rawName: snap.rawName, pid: snap.pid)
            let parsedFlow = LANClassifier.parseFlow(snap.flow)
            let localPort = parsedFlow?.localPort ?? ""
            let mMeta = !localPort.isEmpty ? mihomoSnap.byPort[localPort] : nil
            if let m = mMeta {
                matchedMihomoIDs.insert(m.id)
            }

            let effHost = mMeta?.host ?? ""
            let effRemoteIP: String = {
                if !pair.remoteIP.isEmpty { return pair.remoteIP }
                if let m = mMeta, !m.realDstIP.isEmpty { return m.realDstIP }
                if let m = mMeta, !m.rawDstIP.isEmpty { return m.rawDstIP }
                return parsedFlow?.remoteAddress ?? ""
            }()
            let effRemotePort: String = {
                if let m = mMeta, !m.dstPort.isEmpty { return m.dstPort }
                return parsedFlow?.remotePort ?? ""
            }()
            let effChain = mMeta?.chain ?? ""

            if let pf = parsedFlow, (snap.bytesIn > 0 || snap.bytesOut > 0 || dIn > 0 || dOut > 0) {
                let cUpRate = isBaselineEstablished ? (Double(dOut) / dt) : 0
                let cDownRate = isBaselineEstablished ? (Double(dIn) / dt) : 0
                activeList.append(ActiveConnection(
                    id: "proxy::\(pKey)",
                    process: snap.rawName,
                    pid: snap.pid,
                    displayName: resolved.displayName,
                    bundleId: resolved.bundleId,
                    path: resolved.path,
                    interfaceName: snap.iface,
                    proto: pf.proto,
                    localEndpoint: pf.localEndpoint,
                    localPort: pf.localPort,
                    remoteAddress: effRemoteIP.isEmpty ? pf.remoteAddress : effRemoteIP,
                    remotePort: effRemotePort,
                    state: snap.state,
                    isLAN: false,
                    upRate: cUpRate,
                    downRate: cDownRate,
                    totalBytesOut: snap.bytesOut,
                    totalBytesIn: snap.bytesIn,
                    remoteHostname: effHost,
                    viaProxy: true,
                    proxyChain: effChain
                ))
            }

            if isBaselineEstablished && (dIn > 0 || dOut > 0) {
                var item = proxyClientDeltas[snap.rawName] ?? ProxyClientSampleDelta(
                    process: snap.rawName,
                    bundleId: resolved.bundleId,
                    path: resolved.path
                )
                if item.bundleId.isEmpty && !resolved.bundleId.isEmpty { item.bundleId = resolved.bundleId }
                if item.path.isEmpty && !resolved.path.isEmpty { item.path = resolved.path }
                let usableHintIP = (!effRemoteIP.isEmpty && !LANClassifier.isFakeIP(effRemoteIP) && !effRemoteIP.hasPrefix("127.")) ? effRemoteIP : pair.remoteIP
                if item.remoteHintIP.isEmpty && !usableHintIP.isEmpty { item.remoteHintIP = usableHintIP }
                if !effHost.isEmpty || !usableHintIP.isEmpty {
                    let hKey = !effHost.isEmpty ? effHost.lowercased() : usableHintIP
                    var th = item.targetHints[hKey] ?? ProxyTargetHint(host: effHost, ip: usableHintIP, upBytes: 0, downBytes: 0)
                    th.upBytes &+= dOut
                    th.downBytes &+= dIn
                    if th.ip.isEmpty && !usableHintIP.isEmpty { th.ip = usableHintIP }
                    item.targetHints[hKey] = th
                }
                item.upBytes &+= dOut
                item.downBytes &+= dIn
                proxyClientDeltas[snap.rawName] = item
            }
        }

        // 补充 Mihomo 控制口上报但尚未被 nettop utun/lo0 命中的真实客户端连接（如短连接或 HTTP 复用池连接）
        for m in mihomoSnap.all where !matchedMihomoIDs.contains(m.id) {
            guard !m.process.isEmpty,
                  !ProxyDetector.isProxyCore(m.process),
                  !ProxyDetector.isProxyControllerGUI(m.process),
                  m.process != "NetMeter" else { continue }

            let prevM = mihomoConnHistory[m.id]
            let mDIn: UInt64
            let mDOut: UInt64
            if isBaselineEstablished {
                if let prevM {
                    mDIn = m.downBytes >= prevM.bytesIn ? (m.downBytes - prevM.bytesIn) : 0
                    mDOut = m.upBytes >= prevM.bytesOut ? (m.upBytes - prevM.bytesOut) : 0
                } else {
                    mDIn = m.downBytes <= allowedProxyIn ? m.downBytes : 0
                    mDOut = m.upBytes <= allowedProxyOut ? m.upBytes : 0
                }
            } else {
                mDIn = 0
                mDOut = 0
            }
            mihomoConnHistory[m.id] = SeenEntry(bytesIn: m.downBytes, bytesOut: m.upBytes, lastSeenTs: nowTs)

            let resolved = AppResolver.shared.resolve(rawName: m.process, pid: nil)
            let effPath = !m.processPath.isEmpty ? m.processPath : resolved.path
            let effDisp = AppResolver.shared.displayName(for: m.process, bundleId: resolved.bundleId, path: effPath)
            let shownRemote = !m.realDstIP.isEmpty ? m.realDstIP : (!m.rawDstIP.isEmpty ? m.rawDstIP : (m.host.isEmpty ? "*" : m.host))
            let isDirectChain = m.chain.uppercased() == "DIRECT"

            activeList.append(ActiveConnection(
                id: "mihomo::\(m.id)",
                process: m.process,
                pid: nil,
                displayName: effDisp,
                bundleId: resolved.bundleId,
                path: effPath,
                interfaceName: isDirectChain ? "直连" : "TUN",
                proto: m.proto,
                localEndpoint: m.sourcePort.isEmpty ? m.sourceIP : "\(m.sourceIP):\(m.sourcePort)",
                localPort: m.sourcePort,
                remoteAddress: shownRemote,
                remotePort: m.dstPort,
                state: "Established",
                isLAN: false,
                upRate: isBaselineEstablished ? (Double(mDOut) / dt) : 0,
                downRate: isBaselineEstablished ? (Double(mDIn) / dt) : 0,
                totalBytesOut: m.upBytes,
                totalBytesIn: m.downBytes,
                remoteHostname: m.host,
                viaProxy: !isDirectChain,
                proxyChain: m.chain
            ))

            // 若该进程尚未被 nettop proxyFlowMap 记录增量，则补充进代理客户端归因与真实域名去向提示
            if isBaselineEstablished && !isDirectChain && (mDIn > 0 || mDOut > 0) && proxyClientDeltas[m.process] == nil {
                var item = ProxyClientSampleDelta(
                    process: m.process,
                    bundleId: resolved.bundleId,
                    path: effPath,
                    remoteHintIP: m.realDstIP,
                    upBytes: mDOut,
                    downBytes: mDIn
                )
                if !m.host.isEmpty || !m.realDstIP.isEmpty {
                    let hKey = !m.host.isEmpty ? m.host.lowercased() : m.realDstIP
                    item.targetHints[hKey] = ProxyTargetHint(host: m.host, ip: m.realDstIP, upBytes: mDOut, downBytes: mDIn)
                }
                proxyClientDeltas[m.process] = item
            }
        }

        if mihomoConnHistory.count > 2000 {
            mihomoConnHistory = mihomoConnHistory.filter { nowTs - $0.value.lastSeenTs < 600 }
        }

        if seenHistory.count > 2500 {
            seenHistory = seenHistory.filter { nowTs - $0.value.lastSeenTs < 900 }
            if seenHistory.count > 2000 {
                let dropCount = seenHistory.count - 1600
                let oldestKeys = seenHistory.sorted { $0.value.lastSeenTs < $1.value.lastSeenTs }.prefix(dropCount).map(\.key)
                for k in oldestKeys { seenHistory.removeValue(forKey: k) }
            }
        }
        if proxyClientHistory.count > 2500 {
            proxyClientHistory = proxyClientHistory.filter { nowTs - $0.value.lastSeenTs < 900 }
            if proxyClientHistory.count > 2000 {
                let dropCount = proxyClientHistory.count - 1600
                let oldestKeys = proxyClientHistory.sorted { $0.value.lastSeenTs < $1.value.lastSeenTs }.prefix(dropCount).map(\.key)
                for k in oldestKeys { proxyClientHistory.removeValue(forKey: k) }
            }
        }

        isBaselineEstablished = true
        hasCapturedOnce = true
        lastSampleCapturedAt = frameCapturedAt

        activeList.sort { a, b in
            if abs((a.upRate + a.downRate) - (b.upRate + b.downRate)) > 1 {
                return (a.upRate + a.downRate) > (b.upRate + b.downRate)
            }
            return (a.totalBytesOut + a.totalBytesIn) > (b.totalBytesOut + b.totalBytesIn)
        }

        return FlowSampleOutput(
            now: now,
            dt: dt,
            nettopAvailable: true,
            discoveredProxyPorts: currentProxyPorts,
            wanUpDelta: wanUpTotal,
            wanDownDelta: wanDownTotal,
            lanUpDelta: lanUpTotal,
            lanDownDelta: lanDownTotal,
            processRecords: procRecords,
            proxyClientDeltas: proxyClientDeltas,
            wanDestinationDeltas: wanDestDeltas,
            activeConnections: activeList
        )
    }
}
