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
    @State private var showRawProxyCoreConns: Bool = false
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
        let hasProxiedClientApps = sourceConnections.contains(where: \.viaProxy)

        return sourceConnections.filter { conn in
            // 当已穿透展示真实经代理应用连接时，默认折叠代理内核自身的底层隧道聚合套接字，避免满屏全显示 Clash
            if hasProxiedClientApps
                && !showRawProxyCoreConns
                && selectedAppProcess == "__ALL__"
                && ProxyDetector.isProxyCore(conn.process)
                && !conn.isLAN {
                return false
            }
            switch typeFilter {
            case .all: break
            case .wanOnly: if conn.isLAN { return false }
            case .lanOnly: if !conn.isLAN { return false }
            }
            if selectedAppProcess != "__ALL__" && conn.process != selectedAppProcess {
                return false
            }
            if !q.isEmpty {
                let ptrHost = ReverseDNSResolver.shared.cachedHostname(
                    for: conn.remoteAddress,
                    enabled: appState.settings.reverseDNSEnabled
                )?.lowercased() ?? ""
                let sniHost = conn.remoteHostname.lowercased()
                let geoLabel = appState.diagnostics.cachedGeoBadge(for: conn.remoteAddress)?.displayText.lowercased() ?? ""
                let hit = conn.displayName.lowercased().contains(q)
                    || conn.process.lowercased().contains(q)
                    || conn.remoteAddress.lowercased().contains(q)
                    || conn.remotePort.lowercased().contains(q)
                    || conn.localPort.lowercased().contains(q)
                    || sniHost.contains(q)
                    || ptrHost.contains(q)
                    || conn.proxyChain.lowercased().contains(q)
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
                terminatePortProcess(target, force: false)
            }
            Button("强制结束", role: .destructive) {
                terminatePortProcess(target, force: true)
            }
        } message: { target in
            Text("将结束正在监听端口 :\(target.port) 的「\(target.displayName)」（PID \(target.pid)），请确认已保存相关工作。")
        }
    }

    private func terminatePortProcess(_ target: ListeningPortItem, force: Bool) {
        let expected = !target.path.isEmpty ? target.path : (!target.rawProcess.isEmpty ? target.rawProcess : nil)
        let ok = ListeningPortsScanner.terminateProcess(
            pid: target.pid,
            force: force,
            expectedNameOrPath: expected
        )
        pendingKillPortItem = nil
        if ok {
            appState.showDashboardToast("已\(force ? "强制结束" : "请求退出")「\(target.displayName)」（端口 :\(target.port)）")
        } else {
            appState.showDashboardToast("无法结束「\(target.displayName)」：权限不足或进程已变更")
        }
        schedulePortRescan()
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

                let appFilterItems: [DSAuroraMenuItem] = {
                    var list: [DSAuroraMenuItem] = [
                        DSAuroraMenuItem(id: "__ALL__", title: "全部应用", icon: "square.grid.2x2", isSelected: selectedAppProcess == "__ALL__") {
                            selectedAppProcess = "__ALL__"
                        }
                    ]
                    for (idx, item) in curApps.enumerated() {
                        list.append(
                            DSAuroraMenuItem(
                                id: item.proc,
                                title: item.name,
                                isSelected: selectedAppProcess == item.proc,
                                isDividerBefore: idx == 0
                            ) {
                                selectedAppProcess = item.proc
                            }
                        )
                    }
                    if sourceConnections.contains(where: \.viaProxy) {
                        list.append(
                            DSAuroraMenuItem(
                                id: "__RAW_PROXY__",
                                title: "同时显示代理内核底层连接",
                                icon: "network.badge.shield.half.filled",
                                isSelected: showRawProxyCoreConns,
                                isDividerBefore: true
                            ) {
                                showRawProxyCoreConns.toggle()
                            }
                        )
                    }
                    return list
                }()

                DSAuroraDropdownMenu(items: appFilterItems, width: 220, alignTrailing: false) { isOpen in
                    HStack(spacing: 4) {
                        Image(systemName: "app.badge")
                            .font(.system(size: 10.5))
                            .foregroundStyle(isOpen ? DS.Glass.Accent.blue : .secondary)
                        Text(verbatim: selectedAppDisplayLabel(curApps))
                            .font(.system(size: 11.5, weight: .medium))
                            .lineLimit(1)
                            .frame(maxWidth: 112, alignment: .leading)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .rotationEffect(.degrees(isOpen ? 180 : 0))
                    }
                    .padding(.horizontal, 8.5)
                    .frame(height: 26)
                    .background(
                        isOpen ? DS.Glass.Accent.blue.opacity(0.18) : DS.Colors.subtleFill(colorScheme),
                        in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
                            .strokeBorder(isOpen ? DS.Glass.Accent.blue.opacity(0.45) : DS.Colors.cardBorder(colorScheme), lineWidth: 0.8)
                    )
                }
                .fixedSize(horizontal: true, vertical: false)

                Text(verbatim: filteredConnectionCount >= 250 ? "250+ 条（前 250）" : "\(filteredConnectionCount) 条")
                    .font(DS.Typography.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
                    .foregroundStyle(.secondary)
                    .fixedSize()

                DSInfoHint(
                    text: "列说明：\n• 协议：传输协议（TCP4/TCP6/UDP）及所走网卡（en0 为 Wi-Fi，utun 为代理虚拟网卡）\n• 本地端口：本机发起连接使用的源端口与本机绑定地址（悬浮可看完整 IPv6）\n• 远端目标：正在通信的外部域名或 IP、归属地及代理规则\n• 实时速率 / 连接累计：当前连接的实时吞吐与本次会话建立以来的累计字节（最多展示前 250 条活跃连接）",
                    id: "conn_columns_guide",
                    preferredEdge: .bottom
                )

                Spacer(minLength: 4)

                HStack(spacing: 3) {
                    Toggle("域名解析", isOn: Binding(
                        get: { appState.settings.reverseDNSEnabled },
                        set: { newVal in
                            appState.settings.reverseDNSEnabled = newVal
                            appState.showDashboardToast(newVal ? "已开启域名解析：优先展示真实域名与反向主机名" : "已关闭域名解析：仅展示原始 IP 与端口")
                        }
                    ))
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .font(DS.Typography.secondary)
                    .fixedSize()
                    .dsPointingHand()

                    DSInfoHint(
                        text: "开启后自动将远端目标解析为真实访问网站域名（支持穿透本地代理）或反向 PTR 主机名；关闭则直接显示原始 IP:端口。",
                        id: "conn_rdns_hint"
                    )
                }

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
                .dsPointingHand()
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
                .dsPointingHand(!isScanningPorts)
                .fixedSize()
                .disabled(isScanningPorts)
            }
        }
        .padding(.horizontal, DS.Space.md)
        .frame(height: 40)
    }

    // MARK: - 视图 A：实时活跃连接表格（带国旗/地区标签）

    @ViewBuilder
    private func activeSocketsBody(_ items: [ActiveConnection]) -> some View {
        if !appState.nettopAvailable && !isPaused {
            let last = appState.lastConnectionSampleAt?.formatted(date: .abbreviated, time: .standard)
            DSEmptyStateView(
                symbol: "exclamationmark.triangle",
                title: "暂时无法获取实时连接",
                message: last.map { "上次成功采样时间为 \($0)，恢复后会自动刷新。" }
                    ?? "尚未成功采集连接，恢复后会自动刷新。"
            )
            .frame(maxHeight: .infinity)
        } else if items.isEmpty {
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
                            HStack(spacing: 4) {
                                Text(verbatim: conn.displayName)
                                    .font(DS.Typography.bodyMedium)
                                    .lineLimit(1)
                                if conn.viaProxy {
                                    Text("经代理")
                                        .font(.system(size: 8.5, weight: .semibold))
                                        .foregroundStyle(DS.Colors.download)
                                        .padding(.horizontal, 4.5)
                                        .padding(.vertical, 1)
                                        .background(DS.Colors.download.opacity(0.13), in: Capsule())
                                        .fixedSize()
                                }
                            }
                            if let pid = conn.pid {
                                Text(verbatim: "PID \(pid)")
                                    .font(DS.Typography.monoCaption)
                                    .monospacedDigit()
                                    .lineLimit(1)
                                    .foregroundStyle(.secondary)
                            } else if !conn.process.isEmpty && conn.process != conn.displayName {
                                Text(verbatim: conn.process)
                                    .font(DS.Typography.monoCaption)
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
                    let portLabel: String = (conn.localPort.isEmpty || conn.localPort == "*") ? "—" : ":\(conn.localPort)"
                    let rawLocalAddr: String = {
                        if !conn.localEndpoint.isEmpty && conn.localEndpoint != "*" {
                            return Fmt.maskIP(conn.localEndpoint, masked: appState.settings.maskPublicIPs)
                        }
                        return ""
                    }()
                    let isIPv6 = rawLocalAddr.contains(":")
                    VStack(alignment: .leading, spacing: 1) {
                        Text(verbatim: portLabel)
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .monospacedDigit()
                            .lineLimit(1)
                            .foregroundStyle(.primary.opacity(0.88))
                        if !rawLocalAddr.isEmpty {
                            Text(verbatim: rawLocalAddr)
                                .font(DS.Typography.monoCaption)
                                .monospacedDigit()
                                .lineLimit(1)
                                .truncationMode(isIPv6 ? .middle : .tail)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: 38, alignment: .leading)
                    .dsTooltip(
                        rawLocalAddr.isEmpty
                            ? "本地源端口 \(portLabel)"
                            : "本地地址：\(rawLocalAddr)\n本地端口：\(portLabel)（右键可复制）",
                        id: "conn_local_\(conn.id)"
                    )
                }
                .width(min: 108, ideal: 152, max: 240)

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
            .scrollContentBackground(.hidden)
            .alternatingRowBackgrounds(colorScheme == .dark ? .disabled : .enabled)
            .environment(\.defaultMinListRowHeight, 42)
            .dsAuroraTableStyle(selectionKey: items.count, colorScheme: colorScheme)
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

                        Text(verbatim: Fmt.maskIP(item.bindSummary, masked: appState.settings.maskPublicIPs))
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
                                DSAuroraActionButtonLabel(title: "", icon: "safari")
                            }
                            .buttonStyle(.plain)
                            .dsPointingHand()
                            .accessibilityLabel("在浏览器打开端口 \(item.port)")
                            .dsTooltip("在浏览器打开 127.0.0.1:\(item.port)", id: "port_open_\(item.id)")
                        }

                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString("127.0.0.1:\(item.port)", forType: .string)
                            copiedPortID = item.id
                            appState.showDashboardToast("已复制 127.0.0.1:\(item.port)")
                            Task { @MainActor in
                                try? await Task.sleep(nanoseconds: 1_200_000_000)
                                if copiedPortID == item.id { copiedPortID = nil }
                            }
                        } label: {
                            DSAuroraActionButtonLabel(
                                title: "",
                                icon: copiedPortID == item.id ? "checkmark" : "doc.on.doc",
                                tint: copiedPortID == item.id ? DS.Colors.statusNormal : nil
                            )
                        }
                        .buttonStyle(.plain)
                        .dsPointingHand()
                        .accessibilityLabel("复制本地端口地址 \(item.port)")
                        .dsTooltip("复制 127.0.0.1:\(item.port)", id: "port_copy_\(item.id)")

                        if !item.path.isEmpty {
                            Button {
                                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.path)])
                            } label: {
                                DSAuroraActionButtonLabel(title: "", icon: "folder")
                            }
                            .buttonStyle(.plain)
                            .dsPointingHand()
                            .accessibilityLabel("在访达中显示 \(item.displayName)")
                            .dsTooltip("在访达中定位程序", id: "port_finder_\(item.id)")
                        }

                        Button {
                            pendingKillPortItem = item
                        } label: {
                            DSAuroraActionButtonLabel(title: "释放", icon: "xmark.octagon", destructive: true)
                        }
                        .buttonStyle(.plain)
                        .dsPointingHand()
                        .dsTooltip("结束进程并释放端口 :\(item.port)", id: "port_kill_\(item.id)")
                    }
                    .frame(maxWidth: .infinity, minHeight: 36, alignment: .trailing)
                }
                .width(min: 165, ideal: 185, max: 220)
            }
            .scrollContentBackground(.hidden)
            .alternatingRowBackgrounds(colorScheme == .dark ? .disabled : .enabled)
            .environment(\.defaultMinListRowHeight, 42)
            .dsAuroraTableStyle(selectionKey: items.count, colorScheme: colorScheme)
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
            let resolveOn = appState.settings.reverseDNSEnabled
            let maskedRemote = Fmt.maskIP(conn.remoteAddress, masked: appState.settings.maskPublicIPs)
            let isRemoteIPv6 = maskedRemote.contains(":")
            let maskedEndpoint: String = {
                if conn.remotePort.isEmpty { return maskedRemote }
                return isRemoteIPv6 ? "[\(maskedRemote)]:\(conn.remotePort)" : "\(maskedRemote):\(conn.remotePort)"
            }()
            let ptr = ReverseDNSResolver.shared.cachedHostname(
                for: conn.remoteAddress,
                enabled: resolveOn
            )
            let rawDomain: String? = {
                guard resolveOn else { return nil }
                if !conn.remoteHostname.isEmpty { return conn.remoteHostname }
                return ptr
            }()
            let maskedHost = rawDomain.map { Fmt.maskIP($0, masked: appState.settings.maskPublicIPs) }
            let primaryRemoteDisplay: String = {
                if let host = maskedHost {
                    if conn.remotePort.isEmpty { return host }
                    return host.contains(":") ? "[\(host)]:\(conn.remotePort)" : "\(host):\(conn.remotePort)"
                }
                return maskedEndpoint
            }()
            let norm = DestinationAnalyzer.normalizeDestination(
                remoteIP: conn.remoteAddress,
                ptrHost: !conn.remoteHostname.isEmpty ? conn.remoteHostname : ptr
            )
            let geo = (conn.isLAN || LANClassifier.isFakeIP(conn.remoteAddress)) ? nil : appState.diagnostics.cachedGeoBadge(for: conn.remoteAddress)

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

                    Text(verbatim: primaryRemoteDisplay)
                        .font(DS.Typography.monoSmall)
                        .fontWeight(maskedHost != nil ? .medium : .regular)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .layoutPriority(1)
                        .dsTooltip(
                            maskedHost != nil
                                ? "远端域名：\(primaryRemoteDisplay)\n远端 IP：\(maskedEndpoint)"
                                : "远端端点：\(maskedEndpoint)",
                            id: "conn_remote_\(conn.id)"
                        )

                    if !conn.isLAN && !norm.serviceName.isEmpty && norm.serviceName != "代理网关" {
                        DSServiceBadge(name: norm.serviceName, isProxiedNode: false)
                    }
                }
                if maskedHost != nil {
                    let subInfo = !conn.proxyChain.isEmpty ? "\(maskedEndpoint) · \(conn.proxyChain)" : maskedEndpoint
                    Text(verbatim: subInfo)
                        .font(DS.Typography.monoCaption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else if !conn.proxyChain.isEmpty {
                    Text(verbatim: "节点：\(conn.proxyChain)")
                        .font(DS.Typography.monoCaption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .contextMenu {
                if !conn.isLAN && !LANClassifier.isFakeIP(conn.remoteAddress) {
                    Button {
                        appState.inspectTargetInIPAudit(conn.remoteAddress)
                    } label: {
                        Label("在 IP 体检中心深查 \(maskedRemote)", systemImage: "bolt.shield")
                    }
                }
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(conn.remoteAddress, forType: .string)
                    appState.showDashboardToast("已复制远端 IP 地址")
                } label: {
                    Label("复制远端 IP 地址", systemImage: "doc.on.doc")
                }
                if let dom = (!conn.remoteHostname.isEmpty ? conn.remoteHostname : ptr) {
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(dom, forType: .string)
                        appState.showDashboardToast("已复制远端域名")
                    } label: {
                        Label("复制远端域名 (\(dom))", systemImage: "link")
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
