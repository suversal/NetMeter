import SwiftUI

/// B2 精修版实时活跃连接页：全面采用 DS.* 设计系统 Token，支持顶部统一工具栏搜索联动与优雅空状态
struct ConnectionsPageView: View {
    @ObservedObject var appState: AppState
    @Environment(\.colorScheme) private var colorScheme

    enum TypeFilter: String, CaseIterable, Identifiable {
        case all = "全部"
        case wanOnly = "仅公网"
        case lanOnly = "仅局域网"
        var id: String { rawValue }
    }

    @State private var typeFilter: TypeFilter = .all
    @State private var selectedAppProcess: String = "__ALL__"
    @State private var isPaused: Bool = false
    @State private var frozenConnections: [ActiveConnection] = []

    private var sourceConnections: [ActiveConnection] {
        isPaused ? frozenConnections : appState.activeConnections
    }

    private var availableApps: [(proc: String, name: String)] {
        var seen = Set<String>()
        var out: [(String, String)] = []
        for c in sourceConnections {
            if !seen.contains(c.process) {
                seen.insert(c.process)
                out.append((c.process, c.displayName))
            }
        }
        return out.sorted { $0.1 < $1.1 }
    }

    private var filteredConnections: [ActiveConnection] {
        _ = appState.rdnsVersionTick
        let q = appState.sharedSearchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        return sourceConnections.filter { conn in
            switch typeFilter {
            case .all: break
            case .wanOnly: if conn.isLAN { return false }
            case .lanOnly: if !conn.isLAN { return false }
            }
            if selectedAppProcess != "__ALL__" && conn.process != selectedAppProcess {
                return false
            }
            if !q.isEmpty {
                let host = ReverseDNSResolver.shared.cachedHostname(
                    for: conn.remoteAddress,
                    enabled: appState.settings.reverseDNSEnabled
                )?.lowercased() ?? ""
                let hit = conn.displayName.lowercased().contains(q)
                    || conn.process.lowercased().contains(q)
                    || conn.remoteAddress.lowercased().contains(q)
                    || conn.remotePort.lowercased().contains(q)
                    || conn.localPort.lowercased().contains(q)
                    || host.contains(q)
                if !hit { return false }
            }
            return true
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            filterHeader
            Divider()

            if filteredConnections.isEmpty {
                DSEmptyStateView(
                    symbol: "point.3.connected.trianglepath.dotted",
                    title: "暂无匹配的实时连接",
                    message: appState.sharedSearchText.isEmpty
                        ? "当前筛选条件下没有活跃套接字连接，稍候网络活动发生时将自动刷新。"
                        : "没有连接匹配「\(appState.sharedSearchText)」，可清除搜索词查看全部连接。",
                    actionTitle: appState.sharedSearchText.isEmpty ? nil : "清除过滤条件",
                    action: appState.sharedSearchText.isEmpty ? nil : {
                        appState.sharedSearchText = ""
                        typeFilter = .all
                        selectedAppProcess = "__ALL__"
                    }
                )
                .frame(maxHeight: .infinity)
            } else {
                Table(filteredConnections) {
                    TableColumn("应用") { conn in
                        HStack(spacing: DS.Space.xs) {
                            Image(nsImage: AppResolver.shared.icon(rawName: conn.process, bundleId: conn.bundleId, path: conn.path))
                                .resizable()
                                .frame(width: 20, height: 20)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(verbatim: conn.displayName)
                                    .font(DS.Typography.bodyMedium)
                                    .lineLimit(1)
                                if let pid = conn.pid {
                                    Text(verbatim: "PID \(pid)")
                                        .font(DS.Typography.monoCaption)
                                        .monospacedDigit()
                                        .lineLimit(1)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        .frame(height: 34, alignment: .leading)
                    }
                    .width(min: 150, ideal: 170, max: 270)

                    TableColumn("协议") { conn in
                        VStack(alignment: .leading, spacing: 1) {
                            Text(verbatim: conn.proto)
                                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                .lineLimit(1)
                            Text(verbatim: conn.interfaceName)
                                .font(DS.Typography.monoCaption)
                                .lineLimit(1)
                                .foregroundStyle(.secondary)
                        }
                        .frame(height: 34, alignment: .leading)
                    }
                    .width(min: 48, ideal: 56, max: 85)

                    TableColumn("本地端口") { conn in
                        Text(verbatim: conn.localPort.isEmpty || conn.localPort == "*" ? "*" : ":\(conn.localPort)")
                            .font(DS.Typography.monoSmall)
                            .monospacedDigit()
                            .lineLimit(1)
                            .foregroundStyle(.secondary)
                            .frame(height: 34, alignment: .leading)
                    }
                    .width(min: 52, ideal: 58, max: 85)

                    TableColumn("远端地址 / 域名") { conn in
                        remoteAddressCell(conn)
                            .frame(height: 34, alignment: .leading)
                    }
                    .width(min: 155, ideal: 195, max: 420)

                    TableColumn("类型") { conn in
                        Text(conn.isLAN ? "局域网" : "公网")
                            .font(.system(size: 10, weight: .semibold))
                            .lineLimit(1)
                            .foregroundStyle(conn.isLAN ? DS.Colors.lan : DS.Colors.upload)
                            .padding(.horizontal, 6.5)
                            .padding(.vertical, 2)
                            .background(
                                (conn.isLAN ? DS.Colors.lan : DS.Colors.upload).opacity(0.14),
                                in: Capsule()
                            )
                            .fixedSize()
                            .frame(height: 34)
                    }
                    .width(56)

                    TableColumn("当前速率") { conn in
                        VStack(alignment: .trailing, spacing: 1) {
                            Text(verbatim: "↑\(Fmt.menuRate(conn.upRate))")
                                .lineLimit(1)
                                .foregroundStyle(conn.upRate > 1 ? DS.Colors.upload : .secondary)
                            Text(verbatim: "↓\(Fmt.menuRate(conn.downRate))")
                                .lineLimit(1)
                                .foregroundStyle(conn.downRate > 1 ? DS.Colors.download : .secondary)
                        }
                        .font(DS.Typography.monoSmall)
                        .monospacedDigit()
                        .frame(maxWidth: .infinity, minHeight: 34, maxHeight: 34, alignment: .trailing)
                    }
                    .width(min: 76, ideal: 88, max: 130)

                    TableColumn("连接累计") { conn in
                        VStack(alignment: .trailing, spacing: 1) {
                            Text(verbatim: "↑\(Fmt.bytes(conn.totalBytesOut))")
                                .lineLimit(1)
                                .foregroundStyle(.primary.opacity(0.85))
                            Text(verbatim: "↓\(Fmt.bytes(conn.totalBytesIn))")
                                .lineLimit(1)
                                .foregroundStyle(.secondary)
                        }
                        .font(DS.Typography.monoSmall)
                        .monospacedDigit()
                        .frame(maxWidth: .infinity, minHeight: 34, maxHeight: 34, alignment: .trailing)
                    }
                    .width(min: 76, ideal: 88, max: 130)
                }
            }
        }
    }

    private var filterHeader: some View {
        HStack(spacing: DS.Space.sm) {
            Picker("", selection: $typeFilter) {
                ForEach(TypeFilter.allCases) { f in
                    Text(f.rawValue).tag(f)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 196)

            Picker("应用", selection: $selectedAppProcess) {
                Text("全部应用").tag("__ALL__")
                ForEach(availableApps, id: \.proc) { item in
                    Text(verbatim: item.name).tag(item.proc)
                }
            }
            .frame(width: 180)

            Text(verbatim: "共 \(filteredConnections.count) 条活跃套接字")
                .font(DS.Typography.secondary)
                .monospacedDigit()
                .lineLimit(1)
                .foregroundStyle(.secondary)
                .frame(minWidth: 118, alignment: .leading)

            Spacer(minLength: 4)

            Toggle("反向 DNS", isOn: $appState.settings.reverseDNSEnabled)
                .toggleStyle(.switch)
                .controlSize(.small)
                .font(DS.Typography.secondary)
                .fixedSize()

            Button {
                if !isPaused {
                    frozenConnections = appState.activeConnections
                }
                isPaused.toggle()
            } label: {
                Label(isPaused ? "继续刷新" : "暂停列表", systemImage: isPaused ? "play.fill" : "pause.fill")
                    .font(.system(size: 11.5, weight: .medium))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(.horizontal, DS.Space.md)
        .frame(height: 40)
    }

    @ViewBuilder
    private func remoteAddressCell(_ conn: ActiveConnection) -> some View {
        if conn.remoteAddress == "*" {
            Text(verbatim: "*:*（未连接 / 广播监听）")
                .font(DS.Typography.monoSmall)
                .foregroundStyle(.tertiary)
                .lineLimit(1)
        } else {
            let endpoint = conn.remotePort.isEmpty ? conn.remoteAddress : "\(conn.remoteAddress):\(conn.remotePort)"
            let ptr = ReverseDNSResolver.shared.cachedHostname(
                for: conn.remoteAddress,
                enabled: appState.settings.reverseDNSEnabled
            )
            let norm = DestinationAnalyzer.normalizeDestination(remoteIP: conn.remoteAddress, ptrHost: ptr)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 4) {
                    Text(verbatim: ptr != nil ? "\(ptr!):\(conn.remotePort)" : endpoint)
                        .font(DS.Typography.monoSmall)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if !conn.isLAN && !norm.serviceName.isEmpty {
                        DSServiceBadge(name: norm.serviceName, isProxiedNode: false)
                    }
                }
                if ptr != nil {
                    Text(verbatim: endpoint)
                        .font(DS.Typography.monoCaption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
    }
}
