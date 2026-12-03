import Darwin
import Foundation

/// 异步反向 DNS 解析器（带缓存与并发节流，绝不阻塞主线程，可在设置中关闭）
final class ReverseDNSResolver: @unchecked Sendable {
    static let shared = ReverseDNSResolver()

    private let lock = NSLock()
    private var cache: [String: (host: String?, ts: TimeInterval)] = [:]
    private var inFlight: Set<String> = []
    private var notifyPending = false
    private let queue = DispatchQueue(label: "com.local.netmeter.rdns", qos: .utility, attributes: .concurrent)
    private let semaphore = DispatchSemaphore(value: 4)
    private let ttl: TimeInterval = 1800

    private let maxInFlight = 256

    var onResolved: (@Sendable () -> Void)?

    private init() {}

    func cachedHostname(for ip: String, enabled: Bool) -> String? {
        guard enabled, !ip.isEmpty, ip != "*", !LANClassifier.isFakeIP(ip, isV6: ip.contains(":")) else { return nil }
        let now = Date().timeIntervalSince1970
        lock.lock()
        if let entry = cache[ip], now - entry.ts < ttl {
            lock.unlock()
            return entry.host
        }
        let alreadyRunning = inFlight.contains(ip)
        if !alreadyRunning {
            // 严格限制并发等待队列上限（256），防止冷启动上千并发连接向 GCD 提交无界阻塞任务
            if inFlight.count >= maxInFlight {
                lock.unlock()
                return nil
            }
            inFlight.insert(ip)
        }
        lock.unlock()

        if !alreadyRunning {
            queue.async { [weak self] in
                guard let self else { return }
                self.semaphore.wait()
                let resolved = Self.lookupPTR(ip: ip)
                self.semaphore.signal()

                let finishTs = Date().timeIntervalSince1970
                var shouldScheduleNotify = false
                self.lock.lock()
                self.cache[ip] = (resolved, finishTs)
                if self.cache.count > 2000 {
                    self.cache = self.cache.filter { finishTs - $0.value.ts < self.ttl }
                    if self.cache.count > 1700 {
                        let dropKeys = self.cache.sorted { $0.value.ts < $1.value.ts }.prefix(self.cache.count - 1400).map(\.key)
                        for k in dropKeys { self.cache.removeValue(forKey: k) }
                    }
                }
                self.inFlight.remove(ip)
                if resolved != nil && !self.notifyPending {
                    self.notifyPending = true
                    shouldScheduleNotify = true
                }
                self.lock.unlock()

                if shouldScheduleNotify {
                    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.25) { [weak self] in
                        guard let self else { return }
                        self.lock.lock()
                        self.notifyPending = false
                        self.lock.unlock()
                        self.onResolved?()
                    }
                }
            }
        }
        return nil
    }

    private static func lookupPTR(ip: String) -> String? {
        var hostBuf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        if ip.contains(":") {
            var sin6 = sockaddr_in6()
            sin6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            sin6.sin6_family = sa_family_t(AF_INET6)
            guard inet_pton(AF_INET6, ip, &sin6.sin6_addr) == 1 else { return nil }
            let res = withUnsafePointer(to: &sin6) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    getnameinfo(sa, socklen_t(MemoryLayout<sockaddr_in6>.size), &hostBuf, socklen_t(hostBuf.count), nil, 0, NI_NAMEREQD)
                }
            }
            guard res == 0 else { return nil }
        } else {
            var sin4 = sockaddr_in()
            sin4.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            sin4.sin_family = sa_family_t(AF_INET)
            guard inet_pton(AF_INET, ip, &sin4.sin_addr) == 1 else { return nil }
            let res = withUnsafePointer(to: &sin4) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    getnameinfo(sa, socklen_t(MemoryLayout<sockaddr_in>.size), &hostBuf, socklen_t(hostBuf.count), nil, 0, NI_NAMEREQD)
                }
            }
            guard res == 0 else { return nil }
        }
        let host = String(cString: hostBuf)
        return (host.isEmpty || host == ip) ? nil : host
    }
}
