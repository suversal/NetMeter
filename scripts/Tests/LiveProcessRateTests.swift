import Foundation

enum LiveProcessRateTests {
    static func connection(_ process: String, _ up: Double, _ down: Double = 0,
                                   bundle: String = "", viaProxy: Bool = false, lan: Bool = false) -> ActiveConnection {
        ActiveConnection(
            id: process, process: process, pid: nil, displayName: "Display \(process)", bundleId: bundle, path: "",
            interfaceName: "en0", proto: "tcp4", localEndpoint: "192.0.2.1", localPort: "8000",
            remoteAddress: "198.51.100.5", remotePort: "443", state: "Established", isLAN: lan,
            upRate: up, downRate: down, totalBytesOut: 0, totalBytesIn: 0, viaProxy: viaProxy
        )
    }

    static func run() {
        let proxy = LiveProcessRateItem(process: "Client", displayName: "Display Client", bundleId: "", path: "",
                                        upRate: 2_000_000, downRate: 6_000_000, isProxied: true)
        let via = connection("Client", proxy.upRate, proxy.downRate, viaProxy: true)
        let direct = connection("Direct", 800_000)
        let core = connection("mihomo", 200_000, 0)
        let combined = LiveProcessRates(connections: [direct, core, via], proxied: [proxy], wanUp: 1_000_000, wanDown: 7_000_000)
        expect(combined.ranked.reduce(0) { $0 + $1.upRate } == 1_000_000, "constrain clients to the core upload")
        expect(combined.ranked.allSatisfy { $0.downRate == 0 }, "a zero download cap cannot leak client estimates")
        expect(combined.heavyTransfers.isEmpty, "oversized raw proxy estimates cannot trigger alerts")
        let asynchronous = LiveProcessRates(connections: [direct, connection("mihomo", 900_000)], proxied: [proxy],
                                            wanUp: 1_000_000, wanDown: 0)
        expect(asynchronous.ranked.reduce(0) { $0 + $1.upRate } == 1_000_000,
               "a stale parent cannot exceed the WAN remaining after direct traffic")
        let exact = LiveProcessRates(connections: [via, connection("mihomo", 4_000_000, 6_000_000)],
                                     proxied: [proxy], wanUp: 4_000_000, wanDown: 6_000_000)
        expect(exact.ranked.first { $0.process == "Client" }?.upRate == proxy.upRate, "count proxy connections once")
        expect(exact.ranked.first { $0.process == "mihomo" }?.upRate == 2_000_000, "keep parent residual")
        let fallback = LiveProcessRates(connections: [direct, via, connection("Local", 5_000_000, lan: true)],
                                        proxied: [], wanUp: 1_000_000, wanDown: 0)
        let estimate = fallback.ranked.first { $0.process == "Client" }
        expect(estimate?.upRate == 200_000 && estimate?.isProxied == true, "use only the remaining WAN without a parent")
        expect(fallback.heavyTransfers.isEmpty, "local traffic alone must not trigger WAN alerts")
        let mixed = LiveProcessRates(
            connections: [connection("Client", 500_000, bundle: "app.test"), connection("mihomo", 500_000)],
            proxied: [proxy], wanUp: 1_000_000, wanDown: 0
        )
        expect(mixed.heavyTransfers.count == 1 && mixed.heavyTransfers[0].upRate == 1_000_000,
               "aggregate physical and attributed WAN before comparing the threshold")
        let partial = [connection("Partial", 400_000), connection("Partial", 600_000, bundle: "app.partial")]
        for connections in [partial, Array(partial.reversed())] {
            let rates = LiveProcessRates(connections: connections, proxied: [], wanUp: 1_000_000, wanDown: 0)
            expect(rates.heavyTransfers.first?.bundleId == "app.partial",
                   "incomplete bundle resolution must not make the outcome depend on socket order")
        }
        let many = (0..<25).map { connection("app\($0)", 1_000_000) }
        expect(LiveProcessRates(connections: many, proxied: [], wanUp: 25_000_000, wanDown: 0).heavyTransfers.count == 25,
               "the menu's 20-row limit must not constrain the alert engine")
        let zeroWanStaleCore = LiveProcessRates(
            connections: [connection("mihomo", 1_500_000, 0), via],
            proxied: [proxy], wanUp: 0, wanDown: 0
        )
        expect(zeroWanStaleCore.ranked.isEmpty && zeroWanStaleCore.heavyTransfers.isEmpty,
               "zero WAN rate must clamp stale proxy core rates to zero instead of leaking physical rate")
        let coreOnlyZeroClients = LiveProcessRates(
            connections: [connection("mihomo", 2_000_000, 0)],
            proxied: [LiveProcessRateItem(process: "Tiny", displayName: "Tiny", bundleId: "", path: "",
                                          upRate: 0.2, downRate: 0, isProxied: true)],
            wanUp: 2_000_000, wanDown: 0
        )
        expect(coreOnlyZeroClients.ranked.first?.displayName == "Display mihomo",
               "proxy core must not be labeled 代理自身 when no proxied clients were emitted")
    }
}
