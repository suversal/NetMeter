/// 解析出 bundle ID 时优先按应用匹配，只有一侧缺失时才回退到进程名。
struct TrafficAppHistory: Sendable {
    private var bundles = Set<String>()
    private var processes = Set<String>()
    private var unresolved = Set<String>()

    mutating func insert(process: String, bundleId: String) {
        processes.insert(process)
        if bundleId.isEmpty { unresolved.insert(process) }
        else { bundles.insert(bundleId.lowercased()) }
    }

    func contains(_ item: LiveProcessRateItem) -> Bool {
        if item.bundleId.isEmpty { return processes.contains(item.process) }
        return bundles.contains(item.bundleId.lowercased()) || unresolved.contains(item.process)
    }
}
