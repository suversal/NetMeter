import Foundation

enum TrafficAccountingTests {
    static func run() {
        counterRecovery()
        proxyConservation()
    }

    private final class CounterSource: @unchecked Sendable {
        var now = Date(timeIntervalSince1970: 1_700_000_000)
        var low: [String: IfStat] = [:]
        var full: [String: IfStat] = [:]
        func makeSampler() -> InterfaceSampler {
            InterfaceSampler(
                sysctlProvider: { self.low }, netstatProvider: { self.full },
                bootTimeProvider: { 1000 }, nowProvider: { self.now }
            )
        }
    }

    private static func counterRecovery() {
        let wrap: UInt64 = 1 << 32
        let src = CounterSource()
        let sampler = src.makeSampler()
        let saved = ["en0": [wrap + 1_048_576, 3 * wrap + 50_000]]
        src.low = ["en0": IfStat(ibytes: 1_048_576, obytes: 50_000)]
        let gap = sampler.initializeBaseline(savedBootTime: 1000, savedIfLast: saved)
        expect(gap.gapUp == 0 && gap.gapDown == 0, "missing netstat must not imply a reset")
        expect(sampler.ifLastDictionary == saved, "keep the same-boot high bits before verification")
        var down: UInt64 = 0, up: UInt64 = 0
        for tick in 1...60 {
            src.now.addTimeInterval(1)
            src.low["en0"]!.ibytes += 1024
            src.low["en0"]!.obytes += 2048
            if tick == 60 {
                src.full["en0"] = IfStat(ibytes: wrap + 1_048_576 + 61_440, obytes: 3 * wrap + 50_000 + 122_880)
            }
            let s = sampler.sample()
            up += s.deltaUp
            down += s.deltaDown
        }
        expect(up == 122_880 && down == 61_440, "account only increases while waiting for netstat")
        expect(sampler.cumulative64 == src.full, "converge to verified 64-bit counters")

        src.full = [:]
        src.low = ["en0": IfStat(ibytes: 5000, obytes: 3000)]
        _ = sampler.initializeBaseline(savedBootTime: 1000, savedIfLast: saved)
        src.low["en0"] = IfStat(ibytes: 7000, obytes: 4000)
        let first = sampler.sample()
        src.full = src.low
        let verified = sampler.reconcileAfterWake()
        expect(first.deltaDown + verified.deltaDown == 7000 && first.deltaUp + verified.deltaUp == 4000,
               "reset while stopped must subtract increments already counted")
        expect(verified.startupGap == IfStat(ibytes: 5000, obytes: 3000) && verified.liveUp == 0,
               "never count a delayed restart gap as live throughput")

        src.low = [:]
        src.full = [:]
        _ = sampler.initializeBaseline(savedBootTime: 1000, savedIfLast: saved)
        _ = sampler.sample()
        src.low["en0"] = IfStat(ibytes: 1_048_576, obytes: 50_000)
        src.full["en0"] = IfStat(ibytes: wrap + 1_048_576, obytes: 3 * wrap + 50_000)
        let restored = sampler.reconcileAfterWake()
        expect(restored.deltaUp == 0 && restored.deltaDown == 0, "both sources initially missing an adapter")

        src.full = [:]
        src.low = ["en0": IfStat(ibytes: 7000, obytes: 4000)]
        _ = sampler.initializeBaseline(savedBootTime: 1000, savedIfLast: saved)
        expect(sampler.verifiedBaselines.isEmpty, "exclude provisional history from a reset")
        sampler.discardUnverifiedHistory()
        src.full = src.low
        let afterReset = sampler.reconcileAfterWake()
        expect(afterReset.deltaDown == 0 && afterReset.deltaUp == 0, "do not restore history cleared before verification")

        src.full = [:]
        _ = sampler.initializeBaseline(savedBootTime: 500, savedIfLast: saved)
        expect(sampler.ifLastDictionary.isEmpty, "never persist unverified low bits as a new 64-bit baseline")
        _ = sampler.sample()
        src.low["en0"]!.ibytes += 1200
        src.full["en0"] = IfStat(ibytes: 2 * wrap + 8200, obytes: wrap + 4000)
        let recovered = sampler.reconcileAfterWake()
        expect(recovered.deltaDown == 1200 && recovered.deltaUp == 0, "a different boot cannot inherit high bits")
        expect(sampler.ifLastDictionary["en0"] == [2 * wrap + 8200, wrap + 4000], "resume persistence after recovery")

        src.low = ["en0": IfStat(ibytes: 128, obytes: 0)]
        src.full = ["en0": IfStat(ibytes: wrap - 128, obytes: 0)]
        let crossed = sampler.initializeBaseline(savedBootTime: 1000, savedIfLast: ["en0": [wrap - 128, 0]])
        expect(crossed.gapDown == 256, "first wrap between the two kernel reads")
        src.low["en1"] = IfStat(ibytes: 1200, obytes: 0)
        src.full["en0"] = IfStat(ibytes: wrap + 128, obytes: 0)
        src.full["en1"] = IfStat(ibytes: wrap + 1200, obytes: 0)
        _ = sampler.initializeBaseline(savedBootTime: 0, savedIfLast: [:])
        _ = sampler.sample()
        src.full["en1"] = nil
        src.low["en1"]!.ibytes += 1024
        let partial = sampler.reconcileAfterWake()
        expect(partial.deltaDown == 1024 && sampler.cumulative64["en1"]?.ibytes == wrap + 2224,
               "partial verification must not discard a different adapter's high bits")

        // When sysctl temporarily omits an interface (raw == nil) and netstat lags by <= 4 KiB
        // due to sysctl 1 KiB quantization, reconcile must return 0 rather than a false reset.
        src.low = ["en0": IfStat(ibytes: 100_000, obytes: 100_000)]
        src.full = [:]
        _ = sampler.initializeBaseline(savedBootTime: 0, savedIfLast: [:])
        src.low = [:]
        src.full = ["en0": IfStat(ibytes: 99_500, obytes: 99_500)]
        let quant = sampler.reconcileAfterWake()
        expect(quant.deltaDown == 0 && quant.deltaUp == 0,
               "quantization lag with missing sysctl must not trigger false counter reset")
        expect(quant.liveUp == 0 && quant.liveDown == 0, "liveUp/liveDown must never underflow")
    }

    private static func proxyConservation() {
        let core = AppUsageRow(process: "mihomo", displayName: "Mihomo", bundleId: "", path: "",
                               wanUp: 100, wanDown: 50, lanUp: 0, lanDown: 0, idleWanUp: 20)
        func client(_ name: String, _ up: UInt64, _ idle: UInt64) -> ProxyAttributionRow {
            ProxyAttributionRow(proxyProcess: "mihomo", appProcess: name, displayName: name, bundleId: "", path: "",
                                estWanUp: up, estWanDown: 40, estIdleWanUp: idle)
        }
        let a = client("Reader", 60, 10)
        let b = client("Sync", 25, 8)
        let c = client("Writer", 100, 80)
        for clients in [[], [a], [a, b], [a, c], [c, a], [client("All", 120, 0)]] {
            let rows = ProxyAttributionEngine.merge(rawProcs: [core], proxyAttrs: clients, overrides: [:]).allActive
            expect(rows.reduce(0) { $0 + $1.wanUp } == 100, "preserve uploaded bytes")
            expect(rows.reduce(0) { $0 + $1.wanDown } == 50, "preserve downloaded bytes")
            expect(rows.reduce(0) { $0 + $1.idleWanUp } == 20, "preserve idle uploads")
            expect(rows.allSatisfy { $0.idleWanUp <= $0.wanUp }, "idle uploads are a subset of uploads")
        }
        let split = ProxyAttributionEngine.merge(rawProcs: [core], proxyAttrs: [a], overrides: [:]).allActive
        expect(split.count == 2 && split.allSatisfy { $0.idleWanUp == 10 }, "split idle usage between client and core")
    }
}
