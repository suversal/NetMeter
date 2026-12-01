import Foundation

/// A2 公网上传突发事件自动检测器（公网上传速率 ≥ 阈值并持续 ≥ 设定秒数合并为一个事件，实时持久化到 SQLite）
final class UploadEventDetector: @unchecked Sendable {
    struct ActiveBurst {
        var dbRowId: Int64? = nil
        let locationId: String
        let startTs: Int
        var lastAboveTs: Int
        var currentEndTs: Int
        var totalWanUp: UInt64 = 0
        var peakRateBps: Double = 0
        var wasIdle: Bool = false
        var appBytes: [String: UploadEventAppSlice] = [:]
        var destBytes: [String: UploadEventDestSlice] = [:]
        var rateSeries: [Double] = []
        var sampleStride: Int = 1
        var rawSampleCounter: Int = 0
    }

    private var currentBurst: ActiveBurst? = nil
    /// 允许短暂 4 秒速率波动回落而不切断同一连续上传任务
    private let graceDipSeconds: Int = 4

    func reset() {
        currentBurst = nil
    }

    func processSample(
        now: Date,
        locationId: String,
        wanUpRateBps: Double,
        wanUpDeltaBytes: UInt64,
        isIdle: Bool,
        thresholdMbps: Double,
        minDurationSeconds: Int,
        appSlices: [UploadEventAppSlice],
        destSlices: [UploadEventDestSlice],
        db: Database
    ) -> UploadEventRecord? {
        let nowTs = Int(now.timeIntervalSince1970)
        let thresholdBps = max(10_000, (thresholdMbps * 1_000_000.0) / 8.0)
        let requiredDuration = max(6, minDurationSeconds)
        let isAbove = wanUpRateBps >= thresholdBps

        // 若中途切换了网络环境（如家庭 Wi-Fi 切到手机热点），先将旧网络上的突发事件封口，防止跨网络混账
        if let existing = currentBurst, existing.locationId != locationId {
            if (existing.lastAboveTs - existing.startTs) >= requiredDuration || existing.dbRowId != nil {
                var closing = existing
                closing.currentEndTs = max(closing.startTs + 1, closing.lastAboveTs)
                let finalRec = makeRecord(from: closing, isOngoing: false, overrideId: closing.dbRowId ?? 0)
                _ = db.upsertUploadEvent(finalRec)
            }
            currentBurst = nil
        }

        if isAbove {
            var burst = currentBurst ?? ActiveBurst(
                locationId: locationId,
                startTs: nowTs,
                lastAboveTs: nowTs,
                currentEndTs: nowTs
            )
            burst.lastAboveTs = nowTs
            burst.currentEndTs = nowTs
            burst.totalWanUp &+= wanUpDeltaBytes
            burst.peakRateBps = max(burst.peakRateBps, wanUpRateBps)
            if isIdle { burst.wasIdle = true }

            for s in appSlices where s.bytes > 0 {
                if let ex = burst.appBytes[s.displayName] {
                    burst.appBytes[s.displayName] = UploadEventAppSlice(
                        process: ex.process,
                        displayName: ex.displayName,
                        bundleId: ex.bundleId.isEmpty ? s.bundleId : ex.bundleId,
                        path: ex.path.isEmpty ? s.path : ex.path,
                        bytes: ex.bytes &+ s.bytes,
                        isProxied: ex.isProxied || s.isProxied
                    )
                } else {
                    burst.appBytes[s.displayName] = s
                }
            }

            for d in destSlices where d.bytes > 0 {
                if let ex = burst.destBytes[d.destKey] {
                    burst.destBytes[d.destKey] = UploadEventDestSlice(
                        destKey: d.destKey,
                        serviceName: ex.serviceName.isEmpty ? d.serviceName : ex.serviceName,
                        bytes: ex.bytes &+ d.bytes,
                        isProxied: ex.isProxied || d.isProxied
                    )
                } else {
                    burst.destBytes[d.destKey] = d
                }
            }

            burst.rawSampleCounter += 1
            if burst.rawSampleCounter % burst.sampleStride == 0 {
                burst.rateSeries.append(wanUpRateBps)
                if burst.rateSeries.count > 120 {
                    // 等步长抽稀采样点，同时翻倍后续采样步长以保持全序列时间轴比例均匀
                    burst.rateSeries = stride(from: 0, to: burst.rateSeries.count, by: 2).map { burst.rateSeries[$0] }
                    burst.sampleStride = min(64, burst.sampleStride * 2)
                }
            }

            // 一旦持续达标满设定秒数（默认 60s），立即写入/更新 SQLite upload_events 表，无需等传输结束即可实时查看
            if (burst.currentEndTs - burst.startTs) >= requiredDuration {
                let rec = makeRecord(from: burst, isOngoing: true)
                let rowId = db.upsertUploadEvent(rec)
                burst.dbRowId = rowId
                currentBurst = burst
                var out = rec
                out = UploadEventRecord(
                    id: rowId,
                    locationId: rec.locationId,
                    startTs: rec.startTs,
                    endTs: rec.endTs,
                    totalWanUp: rec.totalWanUp,
                    peakRateBps: rec.peakRateBps,
                    wasIdle: rec.wasIdle,
                    topApps: rec.topApps,
                    topDestinations: rec.topDestinations,
                    rateSeries: rec.rateSeries,
                    isOngoing: true
                )
                return out
            } else {
                currentBurst = burst
                return nil
            }
        } else {
            guard var burst = currentBurst else { return nil }
            if (nowTs - burst.lastAboveTs) <= graceDipSeconds {
                burst.currentEndTs = nowTs
                burst.totalWanUp &+= wanUpDeltaBytes
                burst.rateSeries.append(wanUpRateBps)
                currentBurst = burst
                if let rowId = burst.dbRowId {
                    let rec = makeRecord(from: burst, isOngoing: true, overrideId: rowId)
                    _ = db.upsertUploadEvent(rec)
                    return rec
                }
                return nil
            } else {
                // 突发结束：若已达到最小时长则落盘封口
                if (burst.lastAboveTs - burst.startTs) >= requiredDuration || burst.dbRowId != nil {
                    burst.currentEndTs = max(burst.startTs + 1, burst.lastAboveTs)
                    let finalRec = makeRecord(from: burst, isOngoing: false, overrideId: burst.dbRowId ?? 0)
                    _ = db.upsertUploadEvent(finalRec)
                }
                currentBurst = nil
                return nil
            }
        }
    }

    func finalizeIfNeeded(db: Database) {
        guard let burst = currentBurst else { return }
        if let rowId = burst.dbRowId {
            let finalRec = makeRecord(from: burst, isOngoing: false, overrideId: rowId)
            _ = db.upsertUploadEvent(finalRec)
        }
        currentBurst = nil
    }

    private func makeRecord(from burst: ActiveBurst, isOngoing: Bool, overrideId: Int64 = 0) -> UploadEventRecord {
        let sortedApps = burst.appBytes.values.sorted { $0.bytes > $1.bytes }.prefix(8).map { $0 }
        let sortedDests = burst.destBytes.values.sorted { $0.bytes > $1.bytes }.prefix(8).map { $0 }
        return UploadEventRecord(
            id: burst.dbRowId ?? overrideId,
            locationId: burst.locationId,
            startTs: burst.startTs,
            endTs: max(burst.startTs + 1, burst.currentEndTs),
            totalWanUp: burst.totalWanUp,
            peakRateBps: burst.peakRateBps,
            wasIdle: burst.wasIdle,
            topApps: sortedApps,
            topDestinations: sortedDests,
            rateSeries: burst.rateSeries,
            isOngoing: isOngoing
        )
    }
}
