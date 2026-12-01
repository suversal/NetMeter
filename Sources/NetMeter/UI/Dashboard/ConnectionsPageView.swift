import AppKit
import SwiftUI

enum ConnectionsViewMode: String, CaseIterable, Identifiable, Sendable {
    case activeSockets = "活跃连接"
    case listeningPorts = "监听端口"
    var id: String { rawValue }
}

/// 实时活跃连接（含公网远端国旗归属）与本机监听端口管家（Port Monitor + 暴露检查 + 一键释放端口）双视图页面
struct ConnectionsPageView: View {
    @ObservedObject var appState: AppState
    @Environment(\.colorScheme) private var colorScheme

    enum TypeFilter: String, CaseIterable, Identifiable {
        case all = "全部"
        case wanOnly = "公网"
        case lanOnly = "局域网"
        var id: String { rawValue }
    }

    enum ListenScopeFilter: String, CaseIterable, Identifiable {
        case all = "全部端口"
        case exposedOnly = "对外开放"
        case loopbackOnly = "仅限本机"
        var id: String { rawValue }
    }

    @State private var typeFilter: TypeFilter = .all
    @State private var selectedAppProcess: String = "__ALL__"
    @State private var isPaused: Bool = false
    @State private var frozenConnections: [ActiveConnection] = []

    // 监听端口管家状态
    @State private var listenFilter: ListenScopeFilter = .all
    @State private var listeningPorts: [ListeningPortItem] = []
    @State private var isScanningPorts: Bool = false
    @State private var pendingKillPortItem: ListeningPortItem? = nil
    @State private var copiedPortID: String? = nil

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
                let geoLabel = appState.diagnostics.cachedGeoBadge(for: conn.remoteAddress)?.displayText.lowercased() ?? ""
                let hit = conn.displayName.lowercased().contains(q)
                    || conn.process.lowercased().contains(q)
                    || conn.remoteAddress.lowercased().contains(q)
                    || conn.remotePort.lowercased().contains(q)
                    || conn.localPort.lowercased().contains(q)
                    || host.contains(q)
                    || geoLabel.contains(q)
                if !hit { return false }
            }
            return true
        }
    }

    private var filteredListeningPorts: [ListeningPortItem] {
        let q = appState.sharedSearchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return listeningPorts.filter { item in
            switch listenFilter {
            case .all: break
            case .exposedOnly: if !item.isExposedToLAN { return false }
            case .loopbackOnly: if item.isExposedToLAN { return false }
            }
            if !q.isEmpty {
                let portStr = "\(item.port)"
                let hit = portStr.contains(q)
                    || item.displayName.lowercased().contains(q)
                    || item.rawProcess.lowercased().contains(q)
                    || item.serviceHint.lowercased().contains(q)
                    || item.bindSummary.lowercased().contains(q)
                if !hit { return false }
            }
            return true
        }
    }

    var body: some View {
        let curApps = availableApps
        let curConnections = appState.connectionsViewMode == .activeSockets ? filteredConnections : []
        let curListening = appState.connectionsViewMode == .listeningPorts ? filteredListeningPorts : []

        VStack(spacing: 0) {
            filterHeader(
                curApps: curApps,
                filteredConnectionCount: curConnections.count,
                filteredListeningCount: curListening.count
            )
            Divider()

            if appState.connectionsViewMode == .activeSockets {
                activeSocketsBody(curConnections)
            } else {
                listeningPortsBody(curListening)
            }
        }
        .onAppear {
            prefetchVisibleConnectionGeo()
            if appState.connectionsViewMode == .listeningPorts {
                refreshListeningPorts()
            }
        }
        .onChange(of: appState.connectionsViewMode) { _, newMode in
            if newMode == .listeningPorts {
                refreshListeningPorts()
            } else {
                prefetchVisibleConnectionGeo()
            }
        }
        .onChange(of: appState.activeConnections) { _, _ in
            if appState.connectionsViewMode == .activeSockets && !isPaused {
                prefetchVisibleConnectionGeo()
            }
        }
        .alert(
            "确认结束监听该端口的进程？",
            isPresented: Binding(
                get: { pendingKillPortItem != nil },
                set: { if !$0 { pendingKillPortItem = nil } }
            ),
            presenting: pendingKillPortItem
        ) { target in
            Button("取消", role: .cancel) {
                pendingKillPortItem = nil
            }
            Button("正常退出") {
                _ = ListeningPortsScanner.terminateProcess(pid: target.pid, force: false)
                pendingKillPortItem = nil
                schedulePortRescan()
            }
            Button("强制结束", role: .destructive) {
                _ = ListeningPortsScanner.terminateProcess(pid: target.pid, force: true)
                pendingKillPortItem = nil
                schedulePortRescan()
            }
        } message: { target in
            Text("将结束正在监听端口 :\(target.port) 的「\(target.displayName)」（PID \(target.pid)），请确认已保存相关工作。")
        }
    }

    // MARK: - 顶部统一切换与筛选栏

    private func selectedAppDisplayLabel(_ curApps: [(proc: String, name: String)]) -> String {
        if selectedAppProcess == "__ALL__" { return "全部应用" }
        return curApps.first(where: { $0.proc == selectedAppProcess })?.name ?? selectedAppProcess
    }

    private func filterHeader(
        curApps: [(proc: String, name: String)],
        filteredConnectionCount: Int,
        filteredListeningCount: Int
    ) -> some View {
        HStack(spacing: DS.Space.xs + 2) {
            DSSegmentedControl(
                selection: $appState.connectionsViewMode,
                options: ConnectionsViewMode.allCases.map { DSSegmentedOption($0, $0.rawValue) }
            )

            Divider().frame(height: 16)

            if appState.connectionsViewMode == .activeSockets {
                DSSegmentedControl(
                    selection: $typeFilter,
                    options: TypeFilter.allCases.map { DSSegmentedOption($0, $0.rawValue) }
                )

                Menu {
                    Button {
                        selectedAppProcess = "__ALL__"
                    } label: {
                        if selectedAppProcess == "__ALL__" {
                            Label("全部应用", systemImage: "checkmark")
                        } else {
                            Text("全部应用")
                        }
                    }
                    if !curApps.isEmpty {
                        Divider()
                        ForEach(curApps, id: \.proc) { item in
                            Button {
                                selectedAppProcess = item.proc
                            } label: {
                                if selectedAppProcess == item.proc {
                                    Label(item.name, systemImage: "checkmark")
                                } else {
                                    Text(verbatim: item.name)
                                }
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "app.badge")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                        Text(verbatim: selectedAppDisplayLabel(curApps))
                            .font(.system(size: 11.5, weight: .medium))
                            .lineLimit(1)
                            .frame(maxWidth: 112, alignment: .leading)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 8.5)
                    .frame(height: 26)
                    .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
                            .strokeBorder(DS.Colors.cardBorder(colorScheme), lineWidth: 0.8)
                    )
                }
                .menuStyle(.borderlessButton)
                .fixedSize(horizontal: true, vertical: false)

                Text(verbatim: "\(filteredConnectionCount) 条")
                    .font(DS.Typography.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
                    .foregroundStyle(.secondary)
                    .fixedSize()

                Spacer(minLength: 4)

                Toggle("域名解析", isOn: $appState.settings.reverseDNSEnabled)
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
                    HStack(spacing: 4) {
                        Image(systemName: isPaused ? "play.fill" : "pause.fill")
                            .font(.system(size: 10, weight: .semibold))
                        Text(isPaused ? "恢复" : "暂停")
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    .foregroundStyle(isPaused ? DS.Colors.statusNotice : .primary)
                    .padding(.horizontal, 9)
                    .frame(height: 26)
                    .background(
                        RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
                            .fill(isPaused ? DS.Colors.statusNotice.opacity(0.14) : DS.Colors.subtleFill(colorScheme))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
                            .strokeBorder(isPaused ? DS.Colors.statusNotice.opacity(0.32) : DS.Colors.cardBorder(colorScheme), lineWidth: 0.8)
                    )
                }
                .buttonStyle(.plain)
                .fixedSize()
            } else {
                DSSegmentedControl(
                    selection: $listenFilter,
                    options: ListenScopeFilter.allCases.map { DSSegmentedOption($0, $0.rawValue) }
                )

                let exposedCount = listeningPorts.filter(\.isExposedToLAN).count
                HStack(spacing: 6) {
                    Text(verbatim: "\(filteredListeningCount) 个端口")
                        .font(DS.Typography.secondary)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .fixedSize()

                    if exposedCount > 0 {
                        Text(verbatim: "\(exposedCount) 个局域网可达")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(DS.Colors.statusNotice)
                            .lineLimit(1)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(DS.Colors.statusNotice.opacity(0.13), in: Capsule())
                            .overlay(Capsule().strokeBorder(DS.Colors.statusNotice.opacity(0.26), lineWidth: 0.8))
                            .fixedSize()
                    }
                }

                Spacer(minLength: 4)

                Button {
                    refreshListeningPorts()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 10.5, weight: .semibold))
                        Text(isScanningPorts ? "扫描中…" : "刷新")
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    .padding(.horizontal, 9)
                    .frame(height: 26)
                    .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
                            .strokeBorder(DS.Colors.cardBorder(colorScheme), lineWidth: 0.8)
                    )
                }
                .buttonStyle(.plain)
                .fixedSize()
                .disabled(isScanningPorts)
            }
        }
        .padding(.horizontal, DS.Space.md)
        .frame(height: 42)
    }

    // MARK: - 视图 A：实时活跃连接表格（带国旗/地区标签）

    @ViewBuilder
    private func activeSocketsBody(_ items: [ActiveConnection]) -> some View {
        if items.isEmpty {
            DSEmptyStateView(
                symbol: "point.3.connected.trianglepath.dotted",
                title: "暂无匹配的实时连接",
                message: appState.sharedSearchText.isEmpty
                    ? "当前筛选条件下暂无活跃网络连接，产生网络传输后将实时刷新。"
                    : "没有连接匹配「\(appState.sharedSearchText)」，可清除筛选查看全部连接。",
                actionTitle: appState.sharedSearchText.isEmpty ? nil : "清除筛选",
                action: appState.sharedSearchText.isEmpty ? nil : {
                    appState.sharedSearchText = ""
                    typeFilter = .all
                    selectedAppProcess = "__ALL__"
                }
            )
            .frame(maxHeight: .infinity)
        } else {
            Table(items) {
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
                    .frame(maxWidth: .infinity, minHeight: 38, alignment: .leading)
                    .clipped()
                }
                .width(min: 145, ideal: 170, max: 260)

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
                    .frame(minHeight: 38, alignment: .leading)
                }
                .width(min: 48, ideal: 56, max: 85)

                TableColumn("本地端口") { conn in
                    Text(verbatim: conn.localPort.isEmpty || conn.localPort == "*" ? "*" : ":\(conn.localPort)")
                        .font(DS.Typography.monoSmall)
                        .monospacedDigit()
                        .lineLimit(1)
                        .foregroundStyle(.secondary)
                        .frame(minHeight: 38, alignment: .leading)
                }
                .width(min: 54, ideal: 60, max: 85)

                TableColumn("远端目标 / 归属") { conn in
                    remoteAddressCell(conn)
                        .frame(maxWidth: .infinity, minHeight: 38, alignment: .leading)
                        .clipped()
                }
                .width(min: 180, ideal: 245, max: 450)

                TableColumn("范围") { conn in
                    Text(conn.isLAN ? "局域网" : "公网")
                        .font(.system(size: 10, weight: .semibold))
                        .lineLimit(1)
                        .foregroundStyle(conn.isLAN ? DS.Colors.lan : DS.Colors.upload)
                        .padding(.horizontal, 6.5)
                        .padding(.vertical, 2)
                        .background(
                            (conn.isLAN ? DS.Colors.lan : DS.Colors.upload).opacity(0.13),
                            in: Capsule()
                        )
                        .overlay(
                            Capsule().strokeBorder((conn.isLAN ? DS.Colors.lan : DS.Colors.upload).opacity(0.24), lineWidth: 0.8)
                        )
                        .frame(minHeight: 38)
                }
                .width(min: 64, ideal: 68, max: 78)

                TableColumn("实时速率") { conn in
                    VStack(alignment: .trailing, spacing: 1.5) {
                        Text(verbatim: "↑\(Fmt.menuRate(conn.upRate))")
                            .lineLimit(1)
                            .foregroundStyle(conn.upRate > 1 ? DS.Colors.upload : .secondary)
                        Text(verbatim: "↓\(Fmt.menuRate(conn.downRate))")
                            .lineLimit(1)
                            .foregroundStyle(conn.downRate > 1 ? DS.Colors.download : .secondary)
                    }
                    .font(DS.Typography.monoSmall)
                    .monospacedDigit()
                    .frame(maxWidth: .infinity, minHeight: 38, alignment: .trailing)
                }
                .width(min: 78, ideal: 90, max: 130)

                TableColumn("连接累计") { conn in
                    VStack(alignment: .trailing, spacing: 1.5) {
                        Text(verbatim: "↑\(Fmt.bytes(conn.totalBytesOut))")
                            .lineLimit(1)
                            .foregroundStyle(.primary.opacity(0.85))
                        Text(verbatim: "↓\(Fmt.bytes(conn.totalBytesIn))")
                            .lineLimit(1)
                            .foregroundStyle(.secondary)
                    }
                    .font(DS.Typography.monoSmall)
                    .monospacedDigit()
                    .frame(maxWidth: .infinity, minHeight: 38, alignment: .trailing)
                }
                .width(min: 78, ideal: 90, max: 130)
            }
            .environment(\.defaultMinListRowHeight, 42)
        }
    }

    // MARK: - 视图 B：本机监听端口管家（LISTEN Port Monitor）

    @ViewBuilder
    private func listeningPortsBody(_ items: [ListeningPortItem]) -> some View {
        if isScanningPorts && listeningPorts.isEmpty {
            VStack(spacing: DS.Space.sm) {
                ForEach(0..<6, id: \.self) { _ in
                    DSSkeletonBar(height: 36)
                }
            }
            .padding(DS.Space.lg)
            .frame(maxHeight: .infinity, alignment: .top)
        } else if items.isEmpty {
            DSEmptyStateView(
                symbol: "server.rack",
                title: "没有匹配的 TCP 监听端口",
                message: appState.sharedSearchText.isEmpty
                    ? "当前筛选条件下未发现处于 LISTEN 状态的本机服务端口。"
                    : "没有监听端口匹配「\(appState.sharedSearchText)」（可直接输入端口号如 3000、8080 搜索）。",
                actionTitle: (listenFilter != .all || !appState.sharedSearchText.isEmpty) ? "显示全部监听端口" : nil,
                action: (listenFilter != .all || !appState.sharedSearchText.isEmpty) ? {
                    listenFilter = .all
                    appState.sharedSearchText = ""
                } : nil
            )
            .frame(maxHeight: .infinity)
        } else {
            Table(items) {
                TableColumn("监听端口") { item in
                    HStack(spacing: 6) {
                        Text(verbatim: ":\(item.port)")
                            .font(.system(size: 12.5, weight: .bold, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(item.isExposedToLAN ? DS.Colors.upload : DS.Colors.download)

                        if !item.serviceHint.isEmpty {
                            Text(verbatim: item.serviceHint)
                                .font(.system(size: 9.5, weight: .medium))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(DS.Colors.subtleFill(colorScheme), in: Capsule())
                                .lineLimit(1)
                        }
                    }
                    .frame(height: 36, alignment: .leading)
                }
                .width(min: 140, ideal: 185, max: 260)

                TableColumn("所属应用 / 进程") { item in
                    HStack(spacing: DS.Space.xs) {
                        Image(nsImage: AppResolver.shared.icon(rawName: item.rawProcess, bundleId: item.bundleId, path: item.path))
                            .resizable()
                            .frame(width: 20, height: 20)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(verbatim: item.displayName)
                                .font(DS.Typography.bodyMedium)
                                .lineLimit(1)
                            Text(verbatim: "\(item.rawProcess) · PID \(item.pid)")
                                .font(DS.Typography.monoCaption)
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    .frame(height: 36, alignment: .leading)
                }
                .width(min: 170, ideal: 220, max: 320)

                TableColumn("访问范围") { item in
                    HStack(spacing: 6) {
                        HStack(spacing: 3.5) {
                            Image(systemName: item.isExposedToLAN ? "antenna.radiowaves.left.and.right" : "lock.shield")
                                .font(.system(size: 9.5, weight: .semibold))
                            Text(item.isExposedToLAN ? "局域网可达" : "仅限本机")
                                .font(.system(size: 10, weight: .semibold))
                                .lineLimit(1)
                        }
                        .foregroundStyle(item.isExposedToLAN ? DS.Colors.statusNotice : DS.Colors.statusNormal)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(
                            (item.isExposedToLAN ? DS.Colors.statusNotice : DS.Colors.statusNormal).opacity(0.13),
                            in: Capsule()
                        )

                        Text(verbatim: item.bindSummary)
                            .font(DS.Typography.monoCaption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
                    .clipped()
                }
                .width(min: 185, ideal: 235, max: 340)

                TableColumn("快捷操作") { item in
                    HStack(spacing: 6) {
                        if let url = item.localBrowserURL {
                            Button {
                                NSWorkspace.shared.open(url)
                            } label: {
                                Image(systemName: "safari")
                                    .font(.system(size: 11.5))
                                    .frame(width: 24, height: 22)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .dsTooltip("在浏览器打开 127.0.0.1:\(item.port)", id: "port_open_\(item.id)")
                        }

                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString("127.0.0.1:\(item.port)", forType: .string)
                            copiedPortID = item.id
                            Task { @MainActor in
                                try? await Task.sleep(nanoseconds: 1_200_000_000)
                                if copiedPortID == item.id { copiedPortID = nil }
                            }
                        } label: {
                            Image(systemName: copiedPortID == item.id ? "checkmark" : "doc.on.doc")
                                .font(.system(size: 10.5))
                                .foregroundStyle(copiedPortID == item.id ? DS.Colors.statusNormal : .primary)
                                .frame(width: 24, height: 22)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .dsTooltip("复制 127.0.0.1:\(item.port)", id: "port_copy_\(item.id)")

                        if !item.path.isEmpty {
                            Button {
                                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.path)])
                            } label: {
                                Image(systemName: "folder")
                                    .font(.system(size: 10.5))
                                    .frame(width: 24, height: 22)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .dsTooltip("在访达中定位程序", id: "port_finder_\(item.id)")
                        }

                        Button(role: .destructive) {
                            pendingKillPortItem = item
                        } label: {
                            HStack(spacing: 3) {
                                Image(systemName: "xmark.octagon")
                                    .font(.system(size: 10.5))
                                Text("释放")
                                    .font(.system(size: 10.5, weight: .medium))
                            }
                            .foregroundStyle(DS.Colors.statusAnomaly)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .dsTooltip("结束进程并释放端口 :\(item.port)", id: "port_kill_\(item.id)")
                    }
                    .frame(maxWidth: .infinity, minHeight: 36, alignment: .trailing)
                }
                .width(min: 155, ideal: 175, max: 210)
            }
        }
    }

    @ViewBuilder
    private func remoteAddressCell(_ conn: ActiveConnection) -> some View {
        if conn.remoteAddress == "*" {
            Text(verbatim: "*:*（监听或组播）")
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
            let geo = conn.isLAN ? nil : appState.diagnostics.cachedGeoBadge(for: conn.remoteAddress)

            VStack(alignment: .leading, spacing: 1.5) {
                HStack(spacing: 5) {
                    if let geo, !geo.flag.isEmpty {
                        Text(verbatim: geo.shortLabel.isEmpty ? geo.flag : "\(geo.flag) \(geo.shortLabel)")
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(DS.Colors.subtleFill(colorScheme), in: Capsule())
                    }

                    Text(verbatim: ptr != nil ? "\(ptr!):\(conn.remotePort)" : endpoint)
                        .font(DS.Typography.monoSmall)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .layoutPriority(1)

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
            .contextMenu {
                if !conn.isLAN {
                    Button {
                        appState.inspectTargetInIPAudit(conn.remoteAddress)
                    } label: {
                        Label("在 IP 体检中心深查 \(conn.remoteAddress)", systemImage: "bolt.shield")
                    }
                }
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(conn.remoteAddress, forType: .string)
                } label: {
                    Label("复制远端 IP 地址", systemImage: "doc.on.doc")
                }
                if let ptr {
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(ptr, forType: .string)
                    } label: {
                        Label("复制反向域名 (\(ptr))", systemImage: "link")
                    }
                }
            }
        }
    }

    private func prefetchVisibleConnectionGeo() {
        let wanIPs = sourceConnections
            .filter { !$0.isLAN && $0.remoteAddress != "*" }
            .prefix(20)
            .map(\.remoteAddress)
        if !wanIPs.isEmpty {
            appState.diagnostics.prefetchGeoBadges(for: Array(wanIPs))
        }
    }

    private func refreshListeningPorts() {
        guard !isScanningPorts else { return }
        isScanningPorts = true
        ListeningPortsScanner.scanAsync { items in
            listeningPorts = items
            isScanningPorts = false
        }
    }

    private func schedulePortRescan() {
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 350_000_000)
            refreshListeningPorts()
        }
    }
}
