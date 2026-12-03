import AppKit
import SwiftUI

/// 流量时光机（Time Machine）可复用下钻反查卡片：展示任意选中小时/日期/热力图时段的真实元凶应用与公网去向
struct TimeMachineDrilldownCard: View {
    @ObservedObject var appState: AppState
    let snapshot: Database.TimeMachineDrilldownSnapshot
    var isLoading: Bool = false
    var onClose: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        DSCard(padding: DS.Space.md) {
            VStack(alignment: .leading, spacing: DS.Space.sm) {
                // 顶部标题与三口径摘要胶囊
                HStack(alignment: .center, spacing: DS.Space.xs) {
                    Image(systemName: "clock.arrow.trianglehead.counterclockwise.rotate.90")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(DS.Colors.upload)

                    VStack(alignment: .leading, spacing: 1.5) {
                        Text(verbatim: snapshot.title)
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(.primary)
                        Text(verbatim: snapshot.subtitle)
                            .font(DS.Typography.secondary)
                            .foregroundStyle(.secondary)
                    }

                    Spacer(minLength: 8)

                    HStack(spacing: 8) {
                        metricBadge(label: "公网 ↑", value: Fmt.bytes(snapshot.bucket.wanUp), tint: DS.Colors.upload)
                        metricBadge(label: "公网 ↓", value: Fmt.bytes(snapshot.bucket.wanDown), tint: DS.Colors.download)
                        if snapshot.bucket.idleWanUp > 0 || snapshot.bucket.idleWanDown > 0 {
                            metricBadge(
                                label: "空闲",
                                value: "↑\(Fmt.bytes(snapshot.bucket.idleWanUp)) · ↓\(Fmt.bytes(snapshot.bucket.idleWanDown))",
                                tint: DS.Colors.statusNotice
                            )
                        }
                        if snapshot.bucket.lanUp > 0 || snapshot.bucket.lanDown > 0 {
                            metricBadge(
                                label: "局域网",
                                value: Fmt.bytes(snapshot.bucket.lanUp &+ snapshot.bucket.lanDown),
                                tint: DS.Colors.lan
                            )
                        }
                    }

                    Button(action: onClose) {
                        Image(systemName: "xmark")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 24, height: 22)
                            .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .dsPointingHand()
                    .accessibilityLabel("关闭时段明细")
                    .dsTooltip("关闭详情", id: "tm_close_\(snapshot.id)")
                }

                Divider().opacity(0.6)

                if isLoading {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("正在加载该时段的应用与去向明细…")
                            .font(DS.Typography.secondary)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, minHeight: 72)
                } else if snapshot.topApps.isEmpty && snapshot.topDestinations.isEmpty {
                    Text("该时段暂无应用级公网流量记录（可能仅含局域网传输或底层系统开销）。")
                        .font(DS.Typography.secondary)
                        .foregroundStyle(.secondary)
                        .padding(.vertical, DS.Space.xs)
                } else {
                    HStack(alignment: .top, spacing: DS.Space.md) {
                        // 左栏：该时段主要应用
                        VStack(alignment: .leading, spacing: 6) {
                            Text("主要应用")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(.secondary)

                            let maxAppMetric = max(1, snapshot.topApps.first.map { max($0.wanUp, $0.wanDown) } ?? 1)
                            ForEach(snapshot.topApps.prefix(6)) { app in
                                Button {
                                    appState.openDashboard(section: .apps, focusProcess: app.process)
                                } label: {
                                    VStack(alignment: .leading, spacing: 3) {
                                        HStack(spacing: 6) {
                                            Image(nsImage: AppResolver.shared.icon(rawName: app.process, bundleId: app.bundleId, path: app.path))
                                                .resizable()
                                                .frame(width: 16, height: 16)
                                            Text(verbatim: app.displayName)
                                                .font(DS.Typography.secondaryMedium)
                                                .lineLimit(1)
                                            if app.isProxiedEstimate {
                                                Text("经代理")
                                                    .font(.system(size: 8.5, weight: .semibold))
                                                    .foregroundStyle(DS.Colors.download)
                                                    .padding(.horizontal, 4.5)
                                                    .padding(.vertical, 0.5)
                                                    .background(DS.Colors.download.opacity(0.13), in: Capsule())
                                                    .fixedSize()
                                            }
                                            Spacer(minLength: 4)
                                            Text(verbatim: "↑\(Fmt.bytes(app.wanUp))")
                                                .font(DS.Typography.monoCaption)
                                                .fontWeight(.semibold)
                                                .monospacedDigit()
                                                .foregroundStyle(app.wanUp > 0 ? DS.Colors.upload : .secondary)
                                            Text(verbatim: "↓\(Fmt.bytes(app.wanDown))")
                                                .font(DS.Typography.monoCaption)
                                                .monospacedDigit()
                                                .foregroundStyle(app.wanDown > 0 ? DS.Colors.download : .secondary)
                                                .frame(minWidth: 56, alignment: .trailing)
                                        }
                                        GeometryReader { geo in
                                            ZStack(alignment: .leading) {
                                                Capsule().fill(Color.primary.opacity(0.06))
                                                Capsule()
                                                    .fill(app.wanUp >= app.wanDown ? DS.Colors.uploadGradient : DS.Colors.downloadChartGradient)
                                                    .frame(width: max(4, geo.size.width * (Double(max(app.wanUp, app.wanDown)) / Double(maxAppMetric))))
                                            }
                                        }
                                        .frame(height: 3.5)
                                    }
                                    .padding(.vertical, 2)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .dsPointingHand()
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)

                        Divider()

                        // 右栏：该时段公网去向域名与国家/服务标签
                        VStack(alignment: .leading, spacing: 6) {
                            Text("主要访问去向")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(.secondary)

                            if snapshot.topDestinations.isEmpty {
                                Text("该时段无独立远端域名记录")
                                    .font(DS.Typography.secondary)
                                    .foregroundStyle(.tertiary)
                                    .padding(.top, 4)
                            } else {
                                ForEach(snapshot.topDestinations.prefix(6)) { dest in
                                    let cleanKey = DestinationAnalyzer.cleanDisplayKey(dest.destKey)
                                    let shownKey = Fmt.maskIP(cleanKey, masked: appState.settings.maskPublicIPs)
                                    Button {
                                        appState.sharedSearchText = cleanKey
                                        appState.selectedDashboardSection = .destinations
                                    } label: {
                                        HStack(spacing: 6) {
                                            if let geo = appState.diagnostics.cachedGeoBadge(for: dest.destKey), !geo.flag.isEmpty {
                                                Text(verbatim: geo.flag)
                                                    .font(.system(size: 11))
                                            } else {
                                                Image(systemName: dest.isProxiedNode ? "network.badge.shield.half.filled" : "globe")
                                                    .font(.system(size: 11))
                                                    .foregroundStyle(dest.isProxiedNode ? DS.Colors.lan : DS.Colors.download)
                                            }

                                            Text(verbatim: shownKey)
                                                .font(DS.Typography.monoCaption)
                                                .fontWeight(.medium)
                                                .lineLimit(1)
                                                .truncationMode(.middle)
                                                .layoutPriority(1)

                                            if dest.isProxiedNode || !dest.serviceName.isEmpty {
                                                DSServiceBadge(name: dest.serviceName, isProxiedNode: dest.isProxiedNode)
                                            }

                                            Spacer(minLength: 4)

                                            Text(verbatim: "↑\(Fmt.bytes(dest.wanUp))")
                                                .font(DS.Typography.monoCaption)
                                                .monospacedDigit()
                                                .foregroundStyle(dest.wanUp > 0 ? DS.Colors.upload : .secondary)

                                            Text(verbatim: "↓\(Fmt.bytes(dest.wanDown))")
                                                .font(DS.Typography.monoCaption)
                                                .monospacedDigit()
                                                .foregroundStyle(dest.wanDown > 0 ? DS.Colors.download : .secondary)
                                        }
                                        .frame(height: 22)
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .dsPointingHand()
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        }
        .overlay(
            RoundedRectangle(cornerRadius: DS.Radius.card, style: .continuous)
                .strokeBorder(DS.Colors.upload.opacity(0.38), lineWidth: 1)
        )
        .onAppear {
            appState.diagnostics.prefetchGeoBadges(for: snapshot.topDestinations.map(\.destKey))
        }
        .onChange(of: snapshot.id) { _, _ in
            appState.diagnostics.prefetchGeoBadges(for: snapshot.topDestinations.map(\.destKey))
        }
    }

    private func metricBadge(label: String, value: String, tint: Color) -> some View {
        HStack(spacing: 4) {
            Text(verbatim: label)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.secondary)
            Text(verbatim: value)
                .font(.system(size: 11, weight: .bold, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(tint)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3.5)
        .background(tint.opacity(0.11), in: Capsule())
    }
}
