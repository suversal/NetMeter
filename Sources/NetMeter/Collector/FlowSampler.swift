import Foundation

struct ProxyClientSampleDelta: Sendable {
    var process: String
    var bundleId: String
    var path: String
    var remoteHintIP: String = ""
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
    var wanUpDelta: UInt64
    var wanDownDelta: UInt64
    var lanUpDelta: UInt64
    var lanDownDelta: UInt64
    var processRecords: [String: Database.ProcessDeltaRecord]
    var proxyClientDeltas: [String: ProxyClientSampleDelta]
    var wanDestinationDeltas: [RawWanDestinationDelta]
    let activeConnections: [ActiveConnection]
}

/// 逐连接 nettop 采样器（采集物理网卡连接、经代理客户端连接及 A4 公网远端去向增量）
final class FlowSampler: @unchecked Sendable {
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

    private var seenHistory: [String: SeenEntry] = [:]
    private var proxyClientHistory: [String: SeenEntry] = [:]
    private var discoveredProxyPorts: Set<String> = ProxyDetector.defaultProxyPorts
    private var isBaselineEstablished = false
    private var lastSampleTime = Date()
    private(set) var nettopAvailable = true

    var currentProxyPorts: [Int] {
        discoveredProxyPorts.compactMap { Int($0) }.sorted()
    }

    func establishInitialBaseline(customRules: [CIDRRule]) {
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
        let now = Date()
        let nowTs = now.timeIntervalSince1970
        let dt = max(0.2, now.timeIntervalSince(lastSampleTime))

        guard let out = SafeProcessRunner.run(
            executable: "/usr/bin/nettop",
            arguments: ["-L", "1", "-x", "-n", "-J", "interface,state,bytes_in,bytes_out"],
            timeout: 8.0
        ), !out.timedOut, out.status == 0,
        let text = String(data: out.stdout, encoding: .utf8) else {
            nettopAvailable = false
            lastSampleTime = now
            return FlowSampleOutput(
                now: now,
                dt: dt,
                nettopAvailable: false,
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
        let lines = text.split(whereSeparator: \.isNewline)
        guard !lines.isEmpty else {
            lastSampleTime = now
            return FlowSampleOutput(
                now: now,
                dt: dt,
                nettopAvailable: true,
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

        let headerCols = lines[0].split(separator: ",", omittingEmptySubsequences: false).map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let ifaceCol = headerCols.firstIndex(of: "interface") ?? 1
        let stateCol = headerCols.firstIndex(of: "state") ?? 2
        let inCol = headerCols.firstIndex(of: "bytes_in") ?? 3
        let outCol = headerCols.firstIndex(of: "bytes_out") ?? 4
        let minCols = max(ifaceCol, stateCol, inCol, outCol) + 1

        var physicalMap: [String: ConnSnapshot] = [:]
        var rawCandidateProxyFlows: [ConnSnapshot] = []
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
            guard fieldBuffer.count >= minCols, !fieldBuffer[0].isEmpty else { continue }
            let firstSub = fieldBuffer[0]

            if firstSub.range(of: "<->") != nil {
                guard !curProcToken.isEmpty else { continue }
                let ifaceSub = fieldBuffer[ifaceCol]
                guard let bIn = UInt64(fieldBuffer[inCol]), let bOut = UInt64(fieldBuffer[outCol]) else { continue }
                let stateSub = fieldBuffer[stateCol]
                let iface = String(ifaceSub)

                if Counters.isCounted(iface) {
                    let firstCol = String(firstSub)
                    let key = "\(curProcToken)|\(firstCol)"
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
                } else if ProxyDetector.isProxyCore(curRawName), ifaceSub == "lo0" || ifaceSub.isEmpty {
                    if discoveredProxyPorts.count < 32,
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

            let parsedFlow = LANClassifier.parseFlow(snap.flow)
            let isLanFlow = LANClassifier.isLAN(parsed: parsedFlow, customRules: customRules)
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

                    if let pf = parsedFlow, !pf.remoteAddress.isEmpty && pf.remoteAddress != "*" {
                        wanDestDeltas.append(RawWanDestinationDelta(
                            remoteIP: pf.remoteAddress,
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

            if let parsed = parsedFlow,
               (!parsed.isWildcard || snap.bytesIn > 0 || snap.bytesOut > 0) {
                let connUpRate = isBaselineEstablished ? (Double(dOut) / dt) : 0
                let connDownRate = isBaselineEstablished ? (Double(dIn) / dt) : 0
                activeList.append(ActiveConnection(
                    id: "\(key)|\(snap.iface)",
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
            var isProxyClient = false
            var realPublicHint = ""
            if snap.iface.hasPrefix("utun") {
                let lowerAddr = parsed.remoteAddress.lowercased()
                let isFakeIPv6 = lowerAddr.hasPrefix("fdfe:dcba:") || lowerAddr.hasPrefix("2001:2:") || lowerAddr.hasPrefix("fc00:")
                let isFakeIPv4 = parsed.remoteAddress.hasPrefix("198.18.") || parsed.remoteAddress.hasPrefix("198.19.")
                if isFakeIPv6 || !LANClassifier.isLAN(parsed: parsed, customRules: customRules) {
                    isProxyClient = true
                    if !isFakeIPv4 && !isFakeIPv6 {
                        realPublicHint = parsed.remoteAddress
                    }
                }
            } else if snap.iface == "lo0" {
                if discoveredProxyPorts.contains(parsed.remotePort) && !discoveredProxyPorts.contains(parsed.localPort) {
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

            if isBaselineEstablished && (dIn > 0 || dOut > 0) {
                let resolved = AppResolver.shared.resolve(rawName: snap.rawName, pid: snap.pid)
                var item = proxyClientDeltas[snap.rawName] ?? ProxyClientSampleDelta(
                    process: snap.rawName,
                    bundleId: resolved.bundleId,
                    path: resolved.path
                )
                if item.bundleId.isEmpty && !resolved.bundleId.isEmpty { item.bundleId = resolved.bundleId }
                if item.path.isEmpty && !resolved.path.isEmpty { item.path = resolved.path }
                if item.remoteHintIP.isEmpty && !pair.remoteIP.isEmpty { item.remoteHintIP = pair.remoteIP }
                item.upBytes &+= dOut
                item.downBytes &+= dIn
                proxyClientDeltas[snap.rawName] = item
            }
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
        lastSampleTime = now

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
