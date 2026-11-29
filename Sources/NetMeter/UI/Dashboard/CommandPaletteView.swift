import SwiftUI

/// A10 命令面板（⌘K）：快速搜索并跳转到页面、今日活跃上传 App 或公网域名去向
struct CommandPaletteView: View {
    @ObservedObject var appState: AppState
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @State private var query: String = ""
    @State private var recentDests: [DestinationSummaryRow] = []
    @FocusState private var isFocused: Bool

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private var matchedSections: [DashboardSection] {
        guard !trimmedQuery.isEmpty else { return DashboardSection.allCases }
        return DashboardSection.allCases.filter {
            $0.rawValue.lowercased().contains(trimmedQuery) || $0.group.rawValue.lowercased().contains(trimmedQuery)
        }
    }

    private var matchedApps: [AppUsageRow] {
        let source = appState.allTodayRealApps
        guard !trimmedQuery.isEmpty else { return Array(source.prefix(6)) }
        return source.filter {
            $0.displayName.lowercased().contains(trimmedQuery)
                || $0.process.lowercased().contains(trimmedQuery)
                || $0.bundleId.lowercased().contains(trimmedQuery)
                || $0.category.rawValue.lowercased().contains(trimmedQuery)
        }.prefix(8).map { $0 }
    }

    private var matchedDests: [DestinationSummaryRow] {
        guard !trimmedQuery.isEmpty else { return Array(recentDests.prefix(5)) }
        return recentDests.filter {
            $0.destKey.lowercased().contains(trimmedQuery)
                || $0.serviceName.lowercased().contains(trimmedQuery)
        }.prefix(8).map { $0 }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: DS.Space.xs) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(DS.Colors.download)
                TextField("输入页面名称、应用名称或域名立即跳转…", text: $query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 14))
                    .focused($isFocused)
                    .onSubmit {
                        selectFirstMatch()
                    }
                Button("ESC") {
                    dismiss()
                }
                .font(DS.Typography.monoCaption)
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .padding(DS.Space.md)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: DS.Space.md) {
                    if !matchedSections.isEmpty {
                        VStack(alignment: .leading, spacing: DS.Space.xxs) {
                            sectionHeader("导航页面")
                            ForEach(matchedSections) { sec in
                                Button {
                                    appState.selectedDashboardSection = sec
                                    dismiss()
                                } label: {
                                    HStack(spacing: DS.Space.xs) {
                                        Image(systemName: sec.icon)
                                            .foregroundStyle(DS.Colors.download)
                                            .frame(width: 20)
                                        Text(verbatim: sec.rawValue)
                                            .font(DS.Typography.bodyMedium)
                                        Text(verbatim: sec.group.rawValue)
                                            .font(DS.Typography.secondary)
                                            .foregroundStyle(.secondary)
                                        Spacer()
                                        if let key = sec.shortcutKey {
                                            Text(verbatim: "⌘\(key)")
                                                .font(DS.Typography.monoCaption)
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    .padding(.horizontal, DS.Space.xs)
                                    .padding(.vertical, 6)
                                    .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }

                    if !matchedApps.isEmpty {
                        VStack(alignment: .leading, spacing: DS.Space.xxs) {
                            sectionHeader("今日上传应用")
                            ForEach(matchedApps) { app in
                                Button {
                                    appState.sharedSearchText = app.displayName
                                    appState.openDashboard(section: .apps, focusProcess: app.process)
                                    dismiss()
                                } label: {
                                    HStack(spacing: DS.Space.xs) {
                                        Image(nsImage: AppResolver.shared.icon(rawName: app.process, bundleId: app.bundleId, path: app.path))
                                            .resizable()
                                            .frame(width: 18, height: 18)
                                        Text(verbatim: app.displayName)
                                            .font(DS.Typography.bodyMedium)
                                        DSCategoryBadge(category: app.category)
                                        Spacer()
                                        Text(verbatim: "↑ \(Fmt.bytes(app.wanUp))")
                                            .font(DS.Typography.monoSmall)
                                            .foregroundStyle(DS.Colors.upload)
                                    }
                                    .padding(.horizontal, DS.Space.xs)
                                    .padding(.vertical, 6)
                                    .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }

                    if !matchedDests.isEmpty {
                        VStack(alignment: .leading, spacing: DS.Space.xxs) {
                            sectionHeader("公网域名与去向")
                            ForEach(matchedDests) { d in
                                Button {
                                    appState.sharedSearchText = d.destKey
                                    appState.selectedDashboardSection = .destinations
                                    dismiss()
                                } label: {
                                    HStack(spacing: DS.Space.xs) {
                                        Image(systemName: "globe")
                                            .foregroundStyle(DS.Colors.download)
                                            .frame(width: 18)
                                        Text(verbatim: d.destKey)
                                            .font(DS.Typography.monoSmall)
                                        DSServiceBadge(name: d.serviceName, isProxiedNode: d.isProxiedNode)
                                        Spacer()
                                        Text(verbatim: "↑ \(Fmt.bytes(d.wanUp))")
                                            .font(DS.Typography.monoSmall)
                                            .foregroundStyle(DS.Colors.upload)
                                    }
                                    .padding(.horizontal, DS.Space.xs)
                                    .padding(.vertical, 6)
                                    .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
                .padding(DS.Space.md)
            }
        }
        .frame(width: 520, height: 420)
        .onAppear {
            isFocused = true
            let now = Date()
            appState.db.queryDestinationsAsync(
                from: TimeBucket.startOfDay(now) - 7 * 86400,
                to: TimeBucket.endOfDay(now),
                locationFilter: appState.locationFilter
            ) { list in
                recentDests = list
            }
        }
    }

    private func sectionHeader(_ text: String) -> some View {
        Text(verbatim: text)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 4)
    }

    private func selectFirstMatch() {
        if let app = matchedApps.first, !trimmedQuery.isEmpty {
            appState.sharedSearchText = app.displayName
            appState.openDashboard(section: .apps, focusProcess: app.process)
            dismiss()
        } else if let d = matchedDests.first, !trimmedQuery.isEmpty {
            appState.sharedSearchText = d.destKey
            appState.selectedDashboardSection = .destinations
            dismiss()
        } else if let sec = matchedSections.first {
            appState.selectedDashboardSection = sec
            dismiss()
        }
    }
}
