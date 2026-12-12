import AppKit
import SwiftUI

/// B1 原生 AppKit NSVisualEffectView 桥接（用于侧边栏 .sidebar 毛玻璃材质与浮动面板）
struct DSVisualEffectView: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .sidebar
    var blendingMode: NSVisualEffectView.BlendingMode = .behindWindow
    var state: NSVisualEffectView.State = .followsWindowActiveState

    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = material
        v.blendingMode = blendingMode
        v.state = state
        return v
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = material
        nsView.blendingMode = blendingMode
        nsView.state = state
    }
}

/// 统一美化 SwiftUI Table 在深色微极光模式下的选中行样式（彻底消除 macOS 默认浑浊暖灰选中条，改用与侧边栏一致的透蓝圆角选中胶囊）
private struct DSAuroraTableStyleBridge<SelectionKey: Equatable>: NSViewRepresentable {
    let selectionKey: SelectionKey
    let isDark: Bool

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> NSView {
        let v = NSView(frame: .zero)
        v.isHidden = true
        return v
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.isDark = isDark
        DispatchQueue.main.async {
            context.coordinator.attachIfNeeded(from: nsView)
            context.coordinator.applyRowSelectionStyles()
        }
    }

    @MainActor
    final class Coordinator {
        var isDark: Bool = true
        private weak var tableView: NSTableView?
        private var selectionObserver: NSObjectProtocol?
        private var scrollObserver: NSObjectProtocol?

        deinit {
            if let obs = selectionObserver { NotificationCenter.default.removeObserver(obs) }
            if let obs = scrollObserver { NotificationCenter.default.removeObserver(obs) }
        }

        func attachIfNeeded(from anchor: NSView) {
            if let existing = tableView, existing.window != nil {
                return
            }
            guard let found = findEnclosingOrSiblingTableView(from: anchor) else { return }
            tableView = found

            if let obs = selectionObserver { NotificationCenter.default.removeObserver(obs) }
            if let obs = scrollObserver { NotificationCenter.default.removeObserver(obs) }

            selectionObserver = NotificationCenter.default.addObserver(
                forName: NSTableView.selectionDidChangeNotification,
                object: found,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.applyRowSelectionStyles()
                }
            }

            if let clipView = found.enclosingScrollView?.contentView {
                clipView.postsBoundsChangedNotifications = true
                scrollObserver = NotificationCenter.default.addObserver(
                    forName: NSView.boundsDidChangeNotification,
                    object: clipView,
                    queue: .main
                ) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        self?.applyRowSelectionStyles()
                    }
                }
            }
        }

        func applyRowSelectionStyles() {
            guard let tv = tableView else { return }
            if isDark {
                if tv.selectionHighlightStyle != .none {
                    tv.selectionHighlightStyle = .none
                }
                let fillCG = NSColor(srgbRed: 0.36, green: 0.58, blue: 0.98, alpha: 0.22).cgColor
                let borderCG = NSColor(srgbRed: 0.36, green: 0.58, blue: 0.98, alpha: 0.42).cgColor
                tv.enumerateAvailableRowViews { rowView, row in
                    rowView.wantsLayer = true
                    guard let layer = rowView.layer else { return }
                    if tv.isRowSelected(row) {
                        layer.backgroundColor = fillCG
                        layer.cornerRadius = 10
                        layer.cornerCurve = .continuous
                        layer.borderWidth = 0.75
                        layer.borderColor = borderCG
                    } else {
                        layer.backgroundColor = nil
                        layer.borderWidth = 0
                        layer.borderColor = nil
                    }
                }
            } else {
                if tv.selectionHighlightStyle != .regular {
                    tv.selectionHighlightStyle = .regular
                }
                tv.enumerateAvailableRowViews { rowView, _ in
                    rowView.layer?.backgroundColor = nil
                    rowView.layer?.borderWidth = 0
                    rowView.layer?.borderColor = nil
                }
            }
        }

        private func findEnclosingOrSiblingTableView(from view: NSView) -> NSTableView? {
            var current: NSView? = view
            for _ in 0..<6 {
                guard let node = current else { break }
                if let tv = findTableView(in: node) {
                    return tv
                }
                current = node.superview
            }
            return nil
        }

        private func findTableView(in root: NSView) -> NSTableView? {
            if let tv = root as? NSTableView { return tv }
            for sub in root.subviews {
                if let tv = findTableView(in: sub) { return tv }
            }
            return nil
        }
    }
}

extension View {
    func dsAuroraTableStyle<SelectionKey: Equatable>(selectionKey: SelectionKey, colorScheme: ColorScheme) -> some View {
        self.background(
            DSAuroraTableStyleBridge(selectionKey: selectionKey, isDark: colorScheme == .dark)
        )
    }
}

/// 全局轻量滚动活跃态监测器（非 @Published，零广播开销；在触控板/滚轮滑动及惯性滚动期间静默悬停与重型表格刷新，保障 120Hz ProMotion 满帧顺滑）
@MainActor
final class DSScrollActivityMonitor {
    static let shared = DSScrollActivityMonitor()

    private(set) var isLiveScrolling: Bool = false
    private var inBracketedLiveScroll: Bool = false
    private var wheelCooldownWorkItem: DispatchWorkItem?
    private var startHandlers: [UUID: () -> Void] = [:]
    private var endHandlers: [UUID: () -> Void] = [:]

    private init() {
        let nc = NotificationCenter.default
        nc.addObserver(
            forName: NSScrollView.willStartLiveScrollNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleWillStartLiveScroll()
            }
        }
        nc.addObserver(
            forName: NSScrollView.didLiveScrollNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleDidLiveScroll()
            }
        }
        nc.addObserver(
            forName: NSScrollView.didEndLiveScrollNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleDidEndLiveScroll()
            }
        }
    }

    @discardableResult
    func addScrollStartHandler(_ handler: @escaping () -> Void) -> UUID {
        let id = UUID()
        startHandlers[id] = handler
        return id
    }

    func removeScrollStartHandler(_ id: UUID) {
        startHandlers.removeValue(forKey: id)
    }

    @discardableResult
    func addScrollEndHandler(_ handler: @escaping () -> Void) -> UUID {
        let id = UUID()
        endHandlers[id] = handler
        return id
    }

    func removeScrollEndHandler(_ id: UUID) {
        endHandlers.removeValue(forKey: id)
    }

    private func handleWillStartLiveScroll() {
        wheelCooldownWorkItem?.cancel()
        wheelCooldownWorkItem = nil
        inBracketedLiveScroll = true
        if !isLiveScrolling {
            isLiveScrolling = true
            for handler in startHandlers.values {
                handler()
            }
        }
    }

    private func handleDidLiveScroll() {
        if !isLiveScrolling {
            isLiveScrolling = true
            for handler in startHandlers.values {
                handler()
            }
        }
        if !inBracketedLiveScroll {
            scheduleEndAfterWheelTick()
        }
    }

    private func handleDidEndLiveScroll() {
        inBracketedLiveScroll = false
        wheelCooldownWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.inBracketedLiveScroll else { return }
                if self.isLiveScrolling {
                    self.isLiveScrolling = false
                    for handler in self.endHandlers.values {
                        handler()
                    }
                }
            }
        }
        wheelCooldownWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: item)
    }

    private func scheduleEndAfterWheelTick() {
        wheelCooldownWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.inBracketedLiveScroll else { return }
                if self.isLiveScrolling {
                    self.isLiveScrolling = false
                    for handler in self.endHandlers.values {
                        handler()
                    }
                }
            }
        }
        wheelCooldownWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: item)
    }
}

private struct DSCardHoverModifier: ViewModifier {
    let enabled: Bool
    @Binding var isHovered: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if enabled {
            content
                .animation(DS.Motion.hoverMicro, value: isHovered)
                .onHover { hovering in
                    if hovering && DSScrollActivityMonitor.shared.isLiveScrolling {
                        return
                    }
                    if isHovered != hovering {
                        isHovered = hovering
                    }
                }
        } else {
            content
        }
    }
}

/// B2 标准圆角卡片（12pt 圆角、微高光渐变描边、零离屏高斯阴影合成开销、按需挂载悬停追踪）
struct DSCard<Content: View>: View {
    var padding: CGFloat
    var hoverable: Bool
    let content: Content

    @Environment(\.colorScheme) private var colorScheme
    @State private var isHovered = false

    init(
        padding: CGFloat = DS.Space.md,
        hoverable: Bool = false,
        @ViewBuilder content: () -> Content
    ) {
        self.padding = padding
        self.hoverable = hoverable
        self.content = content()
    }

    var body: some View {
        let cornerR: CGFloat = (colorScheme == .dark) ? DS.Glass.Radius.lg : DS.Radius.card
        content
            .padding(padding)
            .background(
                RoundedRectangle(cornerRadius: cornerR, style: .continuous)
                    .fill(
                        hoverable && isHovered
                            ? AnyShapeStyle(DS.Colors.cardHoverSurface(colorScheme))
                            : AnyShapeStyle(DS.Colors.cardSurfaceGradient(colorScheme))
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: cornerR, style: .continuous)
                    .strokeBorder(
                        DS.Colors.cardBorderGradient(colorScheme, hovered: hoverable && isHovered),
                        lineWidth: colorScheme == .dark ? 0.75 : 1
                    )
            )
            .modifier(DSCardHoverModifier(enabled: hoverable, isHovered: $isHovered))
    }
}

/// B2 三级结论状态圆点与胶囊标签（正常绿 / 留意黄 / 异常红）
enum InsightLevel: String, Codable, Sendable {
    case normal = "正常"
    case notice = "留意"
    case anomaly = "异常"

    var color: Color {
        switch self {
        case .normal: return DS.Colors.statusNormal
        case .notice: return DS.Colors.statusNotice
        case .anomaly: return DS.Colors.statusAnomaly
        }
    }
}

struct DSStatusDot: View {
    let level: InsightLevel
    var size: CGFloat = 8

    var body: some View {
        ZStack {
            Circle()
                .fill(level.color.opacity(0.22))
                .frame(width: size + 5, height: size + 5)
            Circle()
                .fill(level.color)
                .frame(width: size, height: size)
        }
        .frame(width: size + 5, height: size + 5)
    }
}

struct DSStatusBadge: View {
    let level: InsightLevel
    var customText: String? = nil

    var body: some View {
        HStack(spacing: 4.5) {
            DSStatusDot(level: level, size: 6.5)
            Text(verbatim: customText ?? level.rawValue)
                .font(.system(size: 11, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(level.color)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(level.color.opacity(0.12), in: Capsule())
        .overlay(Capsule().strokeBorder(level.color.opacity(0.24), lineWidth: 0.8))
        .fixedSize(horizontal: true, vertical: false)
    }
}

/// 统一精致分段选择器（替代突兀的系统亮蓝 Picker(.segmented)，与全站毛玻璃/微高光设计语言浑然一体）
struct DSSegmentedOption<Value: Hashable>: Identifiable {
    let value: Value
    let label: String
    var icon: String? = nil
    var id: Value { value }

    init(_ value: Value, _ label: String, icon: String? = nil) {
        self.value = value
        self.label = label
        self.icon = icon
    }
}

struct DSSegmentedControl<Value: Hashable>: View {
    @Binding var selection: Value
    let options: [DSSegmentedOption<Value>]
    var height: CGFloat = 26
    var fontSize: CGFloat = 11.5
    var horizontalPadding: CGFloat = 10

    @Environment(\.colorScheme) private var colorScheme
    @Namespace private var segmentNS
    @State private var thumbSelection: Value

    init(
        selection: Binding<Value>,
        options: [DSSegmentedOption<Value>],
        height: CGFloat = 26,
        fontSize: CGFloat = 11.5,
        horizontalPadding: CGFloat = 10
    ) {
        self._selection = selection
        self.options = options
        self.height = height
        self.fontSize = fontSize
        self.horizontalPadding = horizontalPadding
        self._thumbSelection = State(initialValue: selection.wrappedValue)
    }

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options) { opt in
                let isSelected = (thumbSelection == opt.value)
                Button {
                    guard selection != opt.value else { return }
                    // 仅对胶囊滑块自身执行 120Hz 丝滑位移动画，严禁用全局 withAnimation 包裹外部 selection 导致重型 Table / Chart 形变掉帧
                    if DS.Motion.shouldReduceMotion {
                        thumbSelection = opt.value
                    } else {
                        withAnimation(.spring(response: 0.20, dampingFraction: 0.86)) {
                            thumbSelection = opt.value
                        }
                    }
                    selection = opt.value
                } label: {
                    HStack(spacing: 4) {
                        if let icon = opt.icon {
                            Image(systemName: icon)
                                .font(.system(size: fontSize - 1.5, weight: isSelected ? .semibold : .medium))
                        }
                        Text(verbatim: opt.label)
                            .font(.system(size: fontSize, weight: isSelected ? .semibold : .medium))
                            .lineLimit(1)
                    }
                    .foregroundStyle(isSelected ? Color.primary : Color.secondary)
                    .padding(.horizontal, horizontalPadding)
                    .frame(height: height - 4)
                    .background {
                        if isSelected {
                            RoundedRectangle(cornerRadius: DS.Radius.control - 2, style: .continuous)
                                .fill(DS.Colors.controlThumb(colorScheme))
                                .overlay(
                                    RoundedRectangle(cornerRadius: DS.Radius.control - 2, style: .continuous)
                                        .strokeBorder(
                                            colorScheme == .dark ? Color.white.opacity(0.14) : Color.black.opacity(0.08),
                                            lineWidth: 0.8
                                        )
                                )
                                .shadow(
                                    color: Color.black.opacity(colorScheme == .dark ? 0.30 : 0.08),
                                    radius: 2.5,
                                    x: 0,
                                    y: 1
                                )
                                .matchedGeometryEffect(id: "segActiveThumb", in: segmentNS)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .dsPointingHand()
            }
        }
        .onChange(of: selection) { _, newVal in
            if thumbSelection != newVal {
                if DS.Motion.shouldReduceMotion {
                    thumbSelection = newVal
                } else {
                    withAnimation(.spring(response: 0.20, dampingFraction: 0.86)) {
                        thumbSelection = newVal
                    }
                }
            }
        }
        .padding(2)
        .frame(height: height)
        .background(
            RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
                .fill(DS.Colors.controlTrack(colorScheme))
        )
        .overlay(
            RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
                .strokeBorder(DS.Colors.cardBorder(colorScheme), lineWidth: 0.8)
        )
        .fixedSize(horizontal: true, vertical: false)
    }
}

/// 统一筛选胶囊按钮（26pt 标准高度、微描边选中态）
struct DSFilterPill: View {
    let title: String
    var icon: String? = nil
    let isSelected: Bool
    var tint: Color = DS.Colors.download
    let action: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if let icon {
                    Image(systemName: icon)
                        .font(.system(size: 10, weight: .semibold))
                }
                Text(verbatim: title)
                    .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(isSelected ? tint : Color.secondary)
            .padding(.horizontal, 9.5)
            .frame(height: 26)
            .background(
                Capsule()
                    .fill(isSelected ? tint.opacity(colorScheme == .dark ? 0.18 : 0.13) : DS.Colors.subtleFill(colorScheme))
            )
            .overlay(
                Capsule()
                    .strokeBorder(
                        isSelected ? tint.opacity(0.36) : DS.Colors.cardBorder(colorScheme),
                        lineWidth: 0.8
                    )
            )
        }
        .buttonStyle(.plain)
        .dsPointingHand()
        .fixedSize(horizontal: true, vertical: false)
    }
}

/// 纯 SwiftUI 右侧详情分栏容器：严格位于 unifiedToolbar 下方内容区内，根除 macOS Liquid Glass 下系统 .inspector 自动向透明标题栏注入深灰色 NSToolbar 分隔胶囊底座的渲染瑕疵
struct DSInspectorSplitView<MainContent: View, InspectorContent: View>: View {
    @Binding var isPresented: Bool
    var inspectorWidth: CGFloat = 252
    let mainContent: MainContent
    let inspectorContent: InspectorContent

    @Environment(\.colorScheme) private var colorScheme

    init(
        isPresented: Binding<Bool>,
        inspectorWidth: CGFloat = 252,
        @ViewBuilder main: () -> MainContent,
        @ViewBuilder inspector: () -> InspectorContent
    ) {
        self._isPresented = isPresented
        self.inspectorWidth = inspectorWidth
        self.mainContent = main()
        self.inspectorContent = inspector()
    }

    var body: some View {
        HStack(spacing: 0) {
            mainContent
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            if isPresented {
                Divider()
                inspectorContent
                    .frame(width: inspectorWidth)
                    .frame(maxHeight: .infinity, alignment: .top)
                    .background(DS.Colors.inspectorSurface(colorScheme))
            }
        }
    }
}

/// 轻量说明图标（收纳冗长技术口径注脚至悬浮气泡，保持卡片界面清爽精致）
struct DSInfoTipIcon: View {
    let text: String
    let id: String
    var preferredEdge: DSTooltipPreferredEdge = .top

    var body: some View {
        Image(systemName: "info.circle")
            .font(.system(size: 11.5, weight: .regular))
            .foregroundStyle(.tertiary)
            .frame(width: 20, height: 20)
            .contentShape(Rectangle())
            .accessibilityLabel("说明")
            .accessibilityHint(text)
            .dsTooltip(text, id: id, preferredEdge: preferredEdge)
    }
}

/// B2 统一空数据占位组件（SF Symbol 插画 + 一句说明 + 可选引导按钮）
struct DSEmptyStateView: View {
    let symbol: String
    let title: String
    let message: String
    var actionTitle: String? = nil
    var action: (() -> Void)? = nil

    var body: some View {
        VStack(spacing: DS.Space.sm) {
            ZStack {
                Circle()
                    .fill(DS.Colors.download.opacity(0.10))
                    .frame(width: 52, height: 52)
                Image(systemName: symbol)
                    .font(.system(size: 22, weight: .medium))
                    .foregroundStyle(DS.Colors.download)
            }
            Text(verbatim: title)
                .font(DS.Typography.sectionTitle)
                .foregroundStyle(.primary)
            Text(verbatim: message)
                .font(DS.Typography.secondary)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 340)
            if let actionTitle, let action {
                Button(action: action) {
                    Text(verbatim: actionTitle)
                        .font(.system(size: 12, weight: .medium))
                        .padding(.horizontal, DS.Space.sm)
                        .padding(.vertical, 5)
                }
                .buttonStyle(.borderedProminent)
                .dsPointingHand()
                .padding(.top, DS.Space.xxs)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 200)
        .padding(DS.Space.lg)
    }
}

/// B3 配额进度圆环
struct DSProgressRing: View {
    let progress: Double   // 0.0 ... 1.0+
    var size: CGFloat = 38
    var lineWidth: CGFloat = 4.5
    var tint: Color = DS.Colors.upload
    var showPercentageText: Bool = true
    @Environment(\.dsPalette) private var dsPalette

    var body: some View {
        let _ = dsPalette
        let clamped = min(max(progress, 0), 1.0)
        ZStack {
            Circle()
                .stroke(Color.primary.opacity(0.10), lineWidth: lineWidth)
            Circle()
                .trim(from: 0, to: clamped)
                .stroke(tint, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(DS.Motion.panelTransition, value: clamped)
            if showPercentageText {
                Text(String(format: "%.0f%%", min(999, progress * 100)))
                    .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: size, height: size)
    }
}

/// B2 图表浮动十字提示气泡（比例槽位响应外层钳制宽度、单行等宽数字、零布局重排且绝不越界）
struct DSChartTooltipChip: View {
    enum Style {
        case regular   // 238 × 22 pt（适配概览、历史、Popover 60s）
        case compact   // 132 × 20 pt（适配右侧窄栏 Inspector 迷你图，即使最小 224pt 栏宽也不越过 plotRect）

        var totalWidth: CGFloat {
            switch self {
            case .regular: return 238
            case .compact: return 132
            }
        }

        var height: CGFloat {
            switch self {
            case .regular: return 22
            case .compact: return 20
            }
        }

        var fontSize: CGFloat {
            switch self {
            case .regular: return 10
            case .compact: return 8.6
            }
        }
    }

    let title: String
    let uploadText: String
    let downloadText: String
    var style: Style = .regular
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let font = Font.system(size: style.fontSize, weight: .medium, design: .monospaced)
        let hPad: CGFloat = style == .regular ? 8 : 5
        let spacing: CGFloat = style == .regular ? 4 : 3

        GeometryReader { geo in
            let innerW = max(54, geo.size.width - hPad * 2 - spacing * 2)
            let titleW = floor(innerW * (style == .regular ? 0.28 : 0.23))
            let valW = max(16, floor((innerW - titleW) / 2))

            HStack(spacing: spacing) {
                Text(verbatim: title)
                    .font(font)
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                    .foregroundStyle(.secondary)
                    .frame(width: titleW, alignment: .leading)

                Text(verbatim: "↑\(uploadText)")
                    .font(font)
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                    .foregroundStyle(DS.Colors.upload)
                    .frame(width: valW, alignment: .trailing)

                Text(verbatim: "↓\(downloadText)")
                    .font(font)
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                    .foregroundStyle(DS.Colors.download)
                    .frame(width: valW, alignment: .trailing)
            }
            .padding(.horizontal, hPad)
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .background(DS.Colors.cardHoverSurface(colorScheme), in: Capsule())
        .overlay(Capsule().strokeBorder(DS.Colors.cardBorder(colorScheme), lineWidth: 1))
        .shadow(color: .black.opacity(0.14), radius: 4, x: 0, y: 2)
        .allowsHitTesting(false)
    }
}

/// 单序列浮动提示胶囊（用于热力图单元格与事件单曲线悬停，严格服从外层 effectiveW 钳制宽高）
struct DSSingleMetricTooltipChip: View {
    let title: String
    let valueText: String
    var width: CGFloat = 196
    var height: CGFloat = 22
    var accent: Color = DS.Colors.upload
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let font = Font.system(size: height <= 20 ? 9.4 : 10, weight: .medium, design: .monospaced)
        let hPad: CGFloat = 8
        let spacing: CGFloat = 5

        GeometryReader { geo in
            let innerW = max(50, geo.size.width - hPad * 2 - spacing)
            let valW = min(74, floor(innerW * 0.47))
            let titleW = max(20, innerW - valW)

            HStack(spacing: spacing) {
                Text(verbatim: title)
                    .font(font)
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.78)
                    .foregroundStyle(.secondary)
                    .frame(width: titleW, alignment: .leading)

                Text(verbatim: valueText)
                    .font(font)
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.78)
                    .foregroundStyle(accent)
                    .frame(width: valW, alignment: .trailing)
            }
            .padding(.horizontal, hPad)
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .background(DS.Colors.cardHoverSurface(colorScheme), in: Capsule())
        .overlay(Capsule().strokeBorder(DS.Colors.cardBorder(colorScheme), lineWidth: 1))
        .shadow(color: .black.opacity(0.14), radius: 4, x: 0, y: 2)
        .allowsHitTesting(false)
    }
}

/// 图表绘图区内边界钳制浮动定位容器：确保左边缘/右边缘悬停时气泡 100% 保持在 plotRect 内且绝不触发父布局重排
struct DSPlotFloatingTooltip<Content: View>: View {
    let plotRect: CGRect
    let anchorX: CGFloat
    var anchorY: CGFloat? = nil
    let chipWidth: CGFloat
    let chipHeight: CGFloat
    let content: Content

    init(
        plotRect: CGRect,
        anchorX: CGFloat,
        anchorY: CGFloat? = nil,
        chipWidth: CGFloat,
        chipHeight: CGFloat,
        @ViewBuilder content: () -> Content
    ) {
        self.plotRect = plotRect
        self.anchorX = anchorX
        self.anchorY = anchorY
        self.chipWidth = chipWidth
        self.chipHeight = chipHeight
        self.content = content()
    }

    var body: some View {
        let margin: CGFloat = 3
        let effectiveW = min(chipWidth, max(76, plotRect.width - margin * 2))
        let halfW = effectiveW / 2
        let halfH = chipHeight / 2
        let rawX = plotRect.minX + anchorX
        let minX = plotRect.minX + halfW + margin
        let maxX = max(minX, plotRect.maxX - halfW - margin)
        let clampedX = min(max(rawX, minX), maxX)

        let rawY: CGFloat = {
            if let ay = anchorY {
                let above = plotRect.minY + ay - halfH - 8
                if above - halfH >= plotRect.minY + 2 {
                    return above
                }
                return min(plotRect.maxY - halfH - 4, plotRect.minY + ay + halfH + 8)
            }
            return plotRect.minY + halfH + 4
        }()
        let minY = plotRect.minY + halfH + 2
        let maxY = max(minY, plotRect.maxY - halfH - 2)
        let clampedY = min(max(rawY, minY), maxY)

        let ruleX = min(max(rawX, plotRect.minX), plotRect.maxX)

        ZStack(alignment: .topLeading) {
            // 轻量级 Overlay 竖向虚线准星（替代重绘整张 Swift Chart 的 RuleMark，使 120Hz 鼠标移动单帧开销 < 0.08ms）
            if anchorY == nil && plotRect.height > 8 {
                Path { path in
                    path.move(to: CGPoint(x: ruleX, y: plotRect.minY))
                    path.addLine(to: CGPoint(x: ruleX, y: plotRect.maxY))
                }
                .stroke(
                    Color.secondary.opacity(0.46),
                    style: StrokeStyle(lineWidth: 1.0, dash: [3, 3])
                )
            }

            content
                .frame(width: effectiveW, height: chipHeight)
                .position(x: clampedX, y: clampedY)
        }
        .allowsHitTesting(false)
    }
}

/// A1/B5 诊断结论悬浮完整预览卡（不改变父视图尺寸、高不透明度毛玻璃衬底、完整展示多句结论与全部规则明细）
struct DSInsightPreviewOverlayCard: View {
    let insight: DailyInsightSummary
    var footerHint: String? = "点击打开概览"
    var maxHeight: CGFloat = 360
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ViewThatFits(in: .vertical) {
            styledCardShell {
                cardContent
                    .fixedSize(horizontal: false, vertical: true)
            }
            styledCardShell {
                ScrollView(.vertical, showsIndicators: true) {
                    cardContent
                }
                .frame(maxHeight: maxHeight)
            }
        }
        .frame(maxHeight: maxHeight, alignment: .top)
        .allowsHitTesting(false)
    }

    private func styledCardShell<Body: View>(@ViewBuilder _ inner: () -> Body) -> some View {
        inner()
            .background {
                ZStack {
                    RoundedRectangle(cornerRadius: DS.Radius.card, style: .continuous)
                        .fill(.ultraThickMaterial)
                    RoundedRectangle(cornerRadius: DS.Radius.card, style: .continuous)
                        .fill(DS.Colors.floatingPopoverSurface(colorScheme))
                }
            }
            .overlay(
                RoundedRectangle(cornerRadius: DS.Radius.card, style: .continuous)
                    .strokeBorder(insight.level.color.opacity(colorScheme == .dark ? 0.38 : 0.30), lineWidth: 1)
            )
            .shadow(
                color: Color.black.opacity(colorScheme == .dark ? 0.46 : 0.16),
                radius: 14,
                x: 0,
                y: 8
            )
    }

    private var cardContent: some View {
        VStack(alignment: .leading, spacing: DS.Space.xs + 2) {
            HStack(spacing: DS.Space.xs) {
                DSStatusBadge(level: insight.level)
                Text("今日流量洞察")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }

            Text(verbatim: insight.headline)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(.primary)
                .lineSpacing(3)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)

            if !insight.items.isEmpty {
                Divider().opacity(0.65)
                VStack(alignment: .leading, spacing: DS.Space.xs) {
                    ForEach(insight.items) { item in
                        HStack(alignment: .top, spacing: 7) {
                            DSStatusDot(level: item.level, size: 6.5)
                                .padding(.top, 4.5)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: item.title)
                                    .font(.system(size: 11.5, weight: .semibold))
                                    .foregroundStyle(.primary.opacity(0.92))
                                    .fixedSize(horizontal: false, vertical: true)
                                Text(verbatim: item.detail)
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                                    .lineSpacing(2)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer(minLength: 0)
                        }
                    }
                }
            }

            if let footerHint, !footerHint.isEmpty {
                Divider().opacity(0.5)
                HStack(spacing: 4) {
                    Image(systemName: "arrow.up.right.square")
                        .font(.system(size: 9.5))
                    Text(verbatim: footerHint)
                        .font(.system(size: 10))
                        .lineLimit(1)
                    Spacer(minLength: 0)
                }
                .foregroundStyle(.tertiary)
            }
        }
        .padding(DS.Space.sm)
    }
}

/// v3.5 iStat 标志性「居中镜像频谱图」：固定 60 个等宽时间槽位，中央水平零轴线，上半轴向上生长上传柱、下半轴向下生长下载柱，悬停竖向准星与边界钳制浮动气泡（0.0pt 布局位移）
struct DSCenteredMirroredRateChart: View {
    enum AxisSide {
        case leading
        case trailing
        case none
    }

    struct MirroredSlot {
        let index: Int
        let date: Date
        let upRate: Double
        let downRate: Double
    }

    let points: [RatePoint]
    let windowSeconds: TimeInterval
    let scope: RateScopeMode
    var slotCount: Int = 60
    var axisSide: AxisSide = .trailing
    var showBottomTimeAxis: Bool = false
    var externalHoveredPoint: RatePoint? = nil

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dsPalette) private var dsPalette
    @Environment(\.dsBandwidthUnit) private var dsBandwidthUnit

    private var slots: [MirroredSlot] {
        Self.buildSlots(points: points, windowSeconds: windowSeconds, scope: scope, slotCount: slotCount)
    }

    static func buildSlots(
        points: [RatePoint],
        windowSeconds: TimeInterval,
        scope: RateScopeMode,
        slotCount: Int = 60
    ) -> [MirroredSlot] {
        let count = max(12, slotCount)
        let safeWindow = max(10, windowSeconds)
        let slotDt = safeWindow / Double(count)

        let raw: [(ts: Double, up: Double, down: Double)] = points.map { pt in
            let u = max(0, scope == .wanOnly ? pt.wanUpRate : pt.totalUpRate)
            let d = max(0, scope == .wanOnly ? pt.wanDownRate : pt.totalDownRate)
            return (pt.date.timeIntervalSince1970, u, d)
        }

        // 多秒粒度窗口（如 5m = 5s/柱、10m = 10s/柱）按已封口的整秒桶边界聚合均值：
        // 当前未满整桶的秒级采样不触发重绘或量程抖动，整张图严格按 5s / 10s 步进一次。
        if slotDt >= 2.0 {
            let latestTs = points.last?.date.timeIntervalSince1970 ?? Date().timeIntervalSince1970
            let completedEndTs = floor(latestTs / slotDt) * slotDt
            let firstTs = points.first?.date.timeIntervalSince1970 ?? latestTs
            let endTs = firstTs < completedEndTs ? completedEndTs : (completedEndTs + slotDt)
            let startTs = endTs - Double(count) * slotDt

            var result: [MirroredSlot] = []
            result.reserveCapacity(count)
            var cursor = 0

            for i in 0..<count {
                let bucketStart = startTs + Double(i) * slotDt
                let bucketEnd = bucketStart + slotDt
                let slotDate = Date(timeIntervalSince1970: bucketStart)

                while cursor < raw.count && raw[cursor].ts < bucketStart {
                    cursor += 1
                }

                var sumUp: Double = 0
                var sumDown: Double = 0
                var hits = 0
                var scan = cursor
                while scan < raw.count && raw[scan].ts < bucketEnd {
                    sumUp += raw[scan].up
                    sumDown += raw[scan].down
                    hits += 1
                    scan += 1
                }
                cursor = scan

                let uVal = hits > 0 ? (sumUp / Double(hits)) : 0
                let dVal = hits > 0 ? (sumDown / Double(hits)) : 0
                result.append(MirroredSlot(index: i, date: slotDate, upRate: uVal, downRate: dVal))
            }
            return result
        }

        let endDate = points.last?.date ?? Date()
        let endTs = endDate.timeIntervalSince1970
        let startTs = endTs - safeWindow

        var result: [MirroredSlot] = []
        result.reserveCapacity(count)
        var cursor = 0
        let maxBridgeGap = max(5.2, slotDt * 2.8)

        for i in 0..<count {
            let t = startTs + (Double(i) + 0.5) * slotDt
            let slotDate = Date(timeIntervalSince1970: t)

            guard !raw.isEmpty else {
                result.append(MirroredSlot(index: i, date: slotDate, upRate: 0, downRate: 0))
                continue
            }

            while cursor + 1 < raw.count && raw[cursor + 1].ts <= t {
                cursor += 1
            }

            var uVal: Double = 0
            var dVal: Double = 0

            if t < raw[0].ts {
                if raw[0].ts - t <= slotDt * 0.9 {
                    uVal = raw[0].up
                    dVal = raw[0].down
                }
            } else if cursor + 1 < raw.count {
                let p0 = raw[cursor]
                let p1 = raw[cursor + 1]
                let span = p1.ts - p0.ts
                if span > 0.001 && span <= maxBridgeGap {
                    let frac = min(1.0, max(0.0, (t - p0.ts) / span))
                    uVal = p0.up + (p1.up - p0.up) * frac
                    dVal = p0.down + (p1.down - p0.down) * frac
                } else if abs(t - p0.ts) <= slotDt {
                    uVal = p0.up
                    dVal = p0.down
                } else if abs(p1.ts - t) <= slotDt {
                    uVal = p1.up
                    dVal = p1.down
                }
            } else {
                let last = raw[raw.count - 1]
                if t - last.ts <= max(2.5, slotDt * 1.2) {
                    uVal = last.up
                    dVal = last.down
                }
            }

            result.append(MirroredSlot(index: i, date: slotDate, upRate: uVal, downRate: dVal))
        }
        return result
    }

    var body: some View {
        let _ = dsPalette
        let unit = dsBandwidthUnit
        let slotList = slots
        let peakUp = slotList.map(\.upRate).max() ?? 0
        let peakDown = slotList.map(\.downRate).max() ?? 0
        let scaleUp = max(1024.0, peakUp * 1.12)
        let scaleDown = max(1024.0, peakDown * 1.12)
        let axisWidth: CGFloat = {
            switch axisSide {
            case .leading: return 60
            case .trailing: return 54
            case .none: return 0
            }
        }()
        let bottomAxisHeight: CGFloat = showBottomTimeAxis ? 17 : 0

        GeometryReader { geo in
            let plotX: CGFloat = axisSide == .leading ? (axisWidth + 4) : 0
            let plotW: CGFloat = axisSide == .none
                ? max(60, geo.size.width)
                : max(60, geo.size.width - axisWidth - 4)
            let plotH = max(28, geo.size.height - bottomAxisHeight)
            let plotRect = CGRect(x: plotX, y: 0, width: plotW, height: plotH)

            ZStack(alignment: .topLeading) {
                Canvas { ctx, _ in
                    let midY = plotRect.midY
                    let halfH = max(6, (plotRect.height - 4) / 2.0)

                    // 顶部与底部极细虚线参考网格
                    for yPos in [plotRect.minY + 1.5, plotRect.maxY - 1.5] {
                        var gridPath = Path()
                        gridPath.move(to: CGPoint(x: plotRect.minX, y: yPos))
                        gridPath.addLine(to: CGPoint(x: plotRect.maxX, y: yPos))
                        ctx.stroke(
                            gridPath,
                            with: .color(DS.Colors.chartGrid),
                            style: StrokeStyle(lineWidth: 0.5, dash: [3, 3])
                        )
                    }

                    // 中央零轴水平细线
                    var zeroAxis = Path()
                    zeroAxis.move(to: CGPoint(x: plotRect.minX, y: midY))
                    zeroAxis.addLine(to: CGPoint(x: plotRect.maxX, y: midY))
                    ctx.stroke(zeroAxis, with: .color(Color.primary.opacity(0.16)), lineWidth: 0.8)

                    let count = max(1, slotList.count)
                    let gap: CGFloat = max(1.0, min(2.2, plotRect.width * 0.0042))
                    let barW = max(1.6, (plotRect.width - gap * CGFloat(count - 1)) / CGFloat(count))
                    let corner = min(1.8, barW * 0.48)

                    let upShading = GraphicsContext.Shading.linearGradient(
                        Gradient(colors: [DS.Colors.uploadBright, DS.Colors.uploadDeep]),
                        startPoint: CGPoint(x: 0, y: plotRect.minY),
                        endPoint: CGPoint(x: 0, y: midY)
                    )
                    let downShading = GraphicsContext.Shading.linearGradient(
                        Gradient(colors: [DS.Colors.downloadDeep, DS.Colors.downloadBright]),
                        startPoint: CGPoint(x: 0, y: midY),
                        endPoint: CGPoint(x: 0, y: plotRect.maxY)
                    )

                    for s in slotList {
                        let bx = plotRect.minX + CGFloat(s.index) * (barW + gap)

                        if s.upRate > 0.5 {
                            let ratio = min(1.0, s.upRate / scaleUp)
                            let h = max(1.3, CGFloat(pow(ratio, 0.78)) * halfH)
                            let r = CGRect(x: bx, y: midY - 0.6 - h, width: barW, height: h)
                            let path = Path(roundedRect: r, cornerRadius: corner)
                            ctx.fill(path, with: upShading)
                        }

                        if s.downRate > 0.5 {
                            let ratio = min(1.0, s.downRate / scaleDown)
                            let h = max(1.3, CGFloat(pow(ratio, 0.78)) * halfH)
                            let r = CGRect(x: bx, y: midY + 0.6, width: barW, height: h)
                            let path = Path(roundedRect: r, cornerRadius: corner)
                            ctx.fill(path, with: downShading)
                        }
                    }
                }
                .allowsHitTesting(false)

                // 上/中/下固定宽度量程刻度标签（axisSide == .none 时完全隐藏，实现 100% 铺满等宽对齐）
                if axisSide != .none {
                    let labelX: CGFloat = axisSide == .leading ? 0 : (plotRect.maxX + 4)
                    let labelAlign: Alignment = .trailing
                    VStack(spacing: 0) {
                        Text(verbatim: peakUp > 0.5 ? Fmt.menuRate(scaleUp, unit: unit) : Fmt.menuRate(0, unit: unit))
                            .font(.system(size: 8.5, design: .monospaced))
                            .monospacedDigit()
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                            .foregroundStyle(DS.Colors.upload.opacity(0.85))
                            .frame(width: axisWidth, height: 11, alignment: labelAlign)

                        Spacer(minLength: 0)

                        Text("0")
                            .font(.system(size: 8.5, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(.tertiary)
                            .frame(width: axisWidth, height: 11, alignment: labelAlign)

                        Spacer(minLength: 0)

                        Text(verbatim: peakDown > 0.5 ? Fmt.menuRate(scaleDown, unit: unit) : Fmt.menuRate(0, unit: unit))
                            .font(.system(size: 8.5, design: .monospaced))
                            .monospacedDigit()
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                            .foregroundStyle(DS.Colors.download.opacity(0.85))
                            .frame(width: axisWidth, height: 11, alignment: labelAlign)
                    }
                    .frame(width: axisWidth, height: plotH)
                    .offset(x: labelX, y: 0)
                    .allowsHitTesting(false)
                }

                // 可选底部时间刻度行（供概览页大图使用）
                if showBottomTimeAxis && slotList.count >= 5 {
                    let lastIdx = slotList.count - 1
                    let tickSlotIndices = [0, lastIdx / 4, lastIdx / 2, (lastIdx * 3) / 4, lastIdx]
                    HStack(spacing: 0) {
                        ForEach(Array(tickSlotIndices.enumerated()), id: \.offset) { pos, sIdx in
                            if pos > 0 { Spacer(minLength: 0) }
                            Text(verbatim: Fmt.timeHMSFormatter.string(from: slotList[sIdx].date))
                                .font(DS.Typography.monoCaption)
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    .frame(width: plotW, height: 14)
                    .offset(x: plotX, y: plotH + 3)
                    .allowsHitTesting(false)
                }

                // 独立 120Hz 悬停交互与准星浮层（鼠标滑过时底层 120 根频谱柱零重算、零重绘）
                MirroredRateHoverLayer(
                    slotList: slotList,
                    externalHoveredPoint: externalHoveredPoint,
                    plotRect: plotRect,
                    unit: unit
                )
            }
        }
    }

    private struct MirroredRateHoverLayer: View {
        let slotList: [MirroredSlot]
        let externalHoveredPoint: RatePoint?
        let plotRect: CGRect
        let unit: BandwidthUnitFormat

        @State private var hoveredSlotIndex: Int? = nil

        private var activeHover: MirroredSlot? {
            if let hi = hoveredSlotIndex, hi >= 0 && hi < slotList.count {
                return slotList[hi]
            }
            if let ext = externalHoveredPoint, !slotList.isEmpty {
                return slotList.min(by: { abs($0.date.timeIntervalSince(ext.date)) < abs($1.date.timeIntervalSince(ext.date)) })
            }
            return nil
        }

        var body: some View {
            ZStack(alignment: .topLeading) {
                Rectangle()
                    .fill(Color.clear)
                    .frame(width: plotRect.width, height: plotRect.height)
                    .offset(x: plotRect.minX, y: plotRect.minY)
                    .contentShape(Rectangle())
                    .onContinuousHover { phase in
                        if DSScrollActivityMonitor.shared.isLiveScrolling {
                            if hoveredSlotIndex != nil {
                                hoveredSlotIndex = nil
                            }
                            return
                        }
                        switch phase {
                        case .active(let loc):
                            guard !slotList.isEmpty else { return }
                            let ratio = min(0.999, max(0.0, loc.x / max(1, plotRect.width)))
                            let newIdx = min(slotList.count - 1, max(0, Int(ratio * Double(slotList.count))))
                            if hoveredSlotIndex != newIdx {
                                hoveredSlotIndex = newIdx
                            }
                        case .ended:
                            if hoveredSlotIndex != nil {
                                hoveredSlotIndex = nil
                            }
                        }
                    }

                if let hi = activeHover {
                    let count = max(1, slotList.count)
                    let gap: CGFloat = max(1.0, min(2.2, plotRect.width * 0.0042))
                    let barW = max(1.6, (plotRect.width - gap * CGFloat(count - 1)) / CGFloat(count))
                    let anchorX = CGFloat(hi.index) * (barW + gap) + barW / 2.0
                    DSPlotFloatingTooltip(
                        plotRect: plotRect,
                        anchorX: anchorX,
                        chipWidth: DSChartTooltipChip.Style.regular.totalWidth,
                        chipHeight: DSChartTooltipChip.Style.regular.height
                    ) {
                        DSChartTooltipChip(
                            title: Fmt.timeHMSFormatter.string(from: hi.date),
                            uploadText: Fmt.menuRate(hi.upRate, unit: unit),
                            downloadText: Fmt.menuRate(hi.downRate, unit: unit),
                            style: .regular
                        )
                    }
                }
            }
        }
    }
}

// MARK: - 即时零延迟统一浮动提示胶囊（替代系统忽快忽慢的 .help NSToolTipManager，恒定 ~38ms 响应、跨按钮 0ms 平滑跟随、自动边界防裁切、0.0pt 布局位移）

enum DSTooltipPreferredEdge: Equatable, Sendable {
    case top
    case bottom
}

struct DSTooltipItem: Equatable {
    let id: String
    var text: String
    var anchorRect: CGRect
    let preferredEdge: DSTooltipPreferredEdge
}

@MainActor
final class DSTooltipController: ObservableObject {
    @Published private(set) var activeItem: DSTooltipItem? = nil

    private var hoveredId: String? = nil
    private var showTask: Task<Void, Never>? = nil
    private var hideTask: Task<Void, Never>? = nil
    private var scrollObserverToken: UUID? = nil

    init() {
        scrollObserverToken = DSScrollActivityMonitor.shared.addScrollStartHandler { [weak self] in
            self?.clearAll()
        }
    }

    deinit {
        if let token = scrollObserverToken {
            MainActor.assumeIsolated {
                DSScrollActivityMonitor.shared.removeScrollStartHandler(token)
            }
        }
    }

    func setHovering(_ hovering: Bool, item: DSTooltipItem) {
        if hovering {
            guard !item.text.isEmpty, !DSScrollActivityMonitor.shared.isLiveScrolling else {
                clearAll()
                return
            }
            hideTask?.cancel()
            hideTask = nil
            showTask?.cancel()
            showTask = nil
            hoveredId = item.id

            if activeItem != nil {
                // 相邻按钮间横扫移动时 0ms 无缝跟随切换
                withAnimation(DS.Motion.hoverMicro) {
                    activeItem = item
                }
            } else {
                // 首次进入按钮恒定 ~38ms 即时淡入
                showTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 38_000_000)
                    guard !Task.isCancelled, let self, self.hoveredId == item.id else { return }
                    withAnimation(DS.Motion.hoverMicro) {
                        self.activeItem = item
                    }
                }
            }
        } else {
            guard hoveredId == item.id else { return }
            hoveredId = nil
            showTask?.cancel()
            showTask = nil
            hideTask?.cancel()
            hideTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 70_000_000)
                guard !Task.isCancelled, let self, self.hoveredId == nil else { return }
                withAnimation(DS.Motion.hoverMicro) {
                    self.activeItem = nil
                }
            }
        }
    }

    func updateTextIfActive(id: String, text: String) {
        guard activeItem?.id == id else { return }
        if text.isEmpty {
            activeItem = nil
        } else {
            activeItem?.text = text
        }
    }

    func updateAnchorIfActive(id: String, rect: CGRect) {
        guard activeItem?.id == id else { return }
        activeItem?.anchorRect = rect
    }

    func clearIfMatches(id: String) {
        if hoveredId == id { hoveredId = nil }
        if activeItem?.id == id { activeItem = nil }
    }

    func clearAll() {
        showTask?.cancel()
        showTask = nil
        hideTask?.cancel()
        hideTask = nil
        hoveredId = nil
        activeItem = nil
    }
}

private struct DSTooltipControllerKey: EnvironmentKey {
    static let defaultValue: DSTooltipController? = nil
}

private struct DSTooltipSpaceNameKey: EnvironmentKey {
    static let defaultValue: String = "dsTooltipSpace"
}

extension EnvironmentValues {
    var dsTooltipController: DSTooltipController? {
        get { self[DSTooltipControllerKey.self] }
        set { self[DSTooltipControllerKey.self] = newValue }
    }

    var dsTooltipSpaceName: String {
        get { self[DSTooltipSpaceNameKey.self] }
        set { self[DSTooltipSpaceNameKey.self] = newValue }
    }
}

struct DSInstantTooltipHost<Content: View>: View {
    let coordinateSpaceName: String
    let content: Content
    // 使用 @State 而非 @StateObject 持有引用：根级 DashboardView / PopoverView 绝不订阅 activeItem 变化，仅末端气泡浮层局部订阅，实现 120Hz 零整窗重算
    @State private var controller = DSTooltipController()

    init(coordinateSpaceName: String = "dsTooltipSpace", @ViewBuilder content: () -> Content) {
        self.coordinateSpaceName = coordinateSpaceName
        self.content = content()
    }

    fileprivate static func measureBubble(text: String, maxBubbleW: CGFloat) -> (pillW: CGFloat, pillH: CGFloat, isMultiline: Bool) {
        let maxTextW = max(84.0, maxBubbleW - 20.0)
        let nsFont = NSFont.systemFont(ofSize: 11, weight: .medium)
        let para = NSMutableParagraphStyle()
        para.lineSpacing = 2.0
        let attrs: [NSAttributedString.Key: Any] = [.font: nsFont, .paragraphStyle: para]
        let singleLineW = ceil((text as NSString).size(withAttributes: [.font: nsFont]).width)
        let isMultiline = singleLineW > maxTextW
        let measuredRect = (text as NSString).boundingRect(
            with: NSSize(width: maxTextW, height: 480),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: attrs
        )
        let pillW = isMultiline ? min(maxBubbleW, ceil(measuredRect.width) + 20.0) : min(maxBubbleW, singleLineW + 18.0)
        let pillH: CGFloat = isMultiline ? max(26.0, ceil(measuredRect.height) + 12.0) : 24.0
        return (pillW, pillH, isMultiline)
    }

    var body: some View {
        content
            .coordinateSpace(name: coordinateSpaceName)
            .environment(\.dsTooltipController, controller)
            .environment(\.dsTooltipSpaceName, coordinateSpaceName)
            .overlay(alignment: .topLeading) {
                DSTooltipOverlayBubbleLayer(controller: controller)
            }
            .onDisappear {
                controller.clearAll()
            }
    }
}

private struct DSTooltipOverlayBubbleLayer: View {
    @ObservedObject var controller: DSTooltipController
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        if let item = controller.activeItem, !item.text.isEmpty, item.anchorRect.width > 0 {
            GeometryReader { geo in
                let containerW = max(120, geo.size.width)
                let containerH = max(80, geo.size.height)
                let maxBubbleW = min(320.0, containerW - 16.0)
                let m = DSInstantTooltipHost<EmptyView>.measureBubble(text: item.text, maxBubbleW: maxBubbleW)
                let pillW = m.pillW
                let pillH = m.pillH
                let isMultiline = m.isMultiline
                let halfW = pillW / 2.0
                let halfH = pillH / 2.0

                let minX = 8.0 + halfW
                let maxX = max(minX, containerW - 8.0 - halfW)
                let clampedX = min(max(item.anchorRect.midX, minX), maxX)

                let aboveY = item.anchorRect.minY - 6.0 - halfH
                let belowY = item.anchorRect.maxY + 6.0 + halfH
                let useBottom = (item.preferredEdge == .bottom) || (aboveY - halfH < 6.0)
                let rawY = useBottom ? belowY : aboveY
                let minY = 6.0 + halfH
                let maxY = max(minY, containerH - 6.0 - halfH)
                let clampedY = min(max(rawY, minY), maxY)

                Text(verbatim: item.text)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineSpacing(2)
                    .lineLimit(isMultiline ? 8 : 1)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, isMultiline ? 10 : 9)
                    .padding(.vertical, isMultiline ? 6 : 0)
                    .frame(width: pillW, height: pillH, alignment: isMultiline ? .leading : .center)
                    .background {
                        ZStack {
                            RoundedRectangle(cornerRadius: isMultiline ? 8 : 6, style: .continuous)
                                .fill(.ultraThickMaterial)
                            RoundedRectangle(cornerRadius: isMultiline ? 8 : 6, style: .continuous)
                                .fill(DS.Colors.floatingPopoverSurface(colorScheme))
                        }
                    }
                    .overlay(
                        RoundedRectangle(cornerRadius: isMultiline ? 8 : 6, style: .continuous)
                            .strokeBorder(DS.Colors.cardBorder(colorScheme), lineWidth: 1)
                    )
                    .shadow(
                        color: Color.black.opacity(colorScheme == .dark ? 0.36 : 0.14),
                        radius: 8,
                        x: 0,
                        y: 3
                    )
                    .position(x: clampedX, y: clampedY)
            }
            .zIndex(95)
            .allowsHitTesting(false)
            .transition(.opacity)
        }
    }
}

private struct DSInstantTooltipModifier: ViewModifier {
    let text: String
    let id: String
    let preferredEdge: DSTooltipPreferredEdge

    @Environment(\.dsTooltipController) private var controller
    @Environment(\.dsTooltipSpaceName) private var spaceName
    @State private var isHovered: Bool = false
    @State private var anchorRect: CGRect = .zero

    func body(content: Content) -> some View {
        content
            .background {
                if isHovered && !text.isEmpty {
                    GeometryReader { proxy in
                        let rect = proxy.frame(in: .named(spaceName))
                        Color.clear
                            .onAppear {
                                anchorRect = rect
                                controller?.setHovering(
                                    true,
                                    item: DSTooltipItem(
                                        id: id,
                                        text: text,
                                        anchorRect: rect,
                                        preferredEdge: preferredEdge
                                    )
                                )
                            }
                            .onChange(of: rect) { _, newRect in
                                anchorRect = newRect
                                controller?.updateAnchorIfActive(id: id, rect: newRect)
                            }
                    }
                }
            }
            .onHover { hovering in
                if hovering && (text.isEmpty || DSScrollActivityMonitor.shared.isLiveScrolling) {
                    if isHovered {
                        isHovered = false
                    }
                    return
                }
                if isHovered != hovering {
                    isHovered = hovering
                }
                if !hovering {
                    controller?.setHovering(
                        false,
                        item: DSTooltipItem(
                            id: id,
                            text: text,
                            anchorRect: anchorRect,
                            preferredEdge: preferredEdge
                        )
                    )
                }
            }
            .onChange(of: text) { _, newText in
                controller?.updateTextIfActive(id: id, text: newText)
            }
            .onDisappear {
                isHovered = false
                controller?.clearIfMatches(id: id)
            }
            .accessibilityHint(text)
    }
}

extension View {
    func dsTooltip(
        _ text: String,
        id: String,
        preferredEdge: DSTooltipPreferredEdge = .top
    ) -> some View {
        modifier(DSInstantTooltipModifier(text: text, id: id, preferredEdge: preferredEdge))
    }
}

/// 统一专业指标解释小问号标签（悬停或点击弹出通俗解释：「这是什么 + 异常会影响什么」，0.0pt 布局抖动，支持键盘/无障碍访问）
struct DSInfoHint: View {
    let text: String
    let id: String
    var preferredEdge: DSTooltipPreferredEdge = .top
    @State private var isHovered: Bool = false
    @State private var isPopoverShown: Bool = false

    init(_ text: String, id: String, preferredEdge: DSTooltipPreferredEdge = .top) {
        self.text = text
        self.id = id
        self.preferredEdge = preferredEdge
    }

    init(text: String, id: String, preferredEdge: DSTooltipPreferredEdge = .top) {
        self.text = text
        self.id = id
        self.preferredEdge = preferredEdge
    }

    var body: some View {
        Button {
            isPopoverShown.toggle()
        } label: {
            Image(systemName: "questionmark.circle")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle((isHovered || isPopoverShown) ? DS.Colors.download : Color.secondary.opacity(0.68))
                .frame(width: 18, height: 18)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .dsPointingHand()
        .focusEffectDisabled()
        .accessibilityLabel("指标说明")
        .accessibilityValue(text)
        .popover(isPresented: $isPopoverShown, arrowEdge: preferredEdge == .bottom ? .bottom : .top) {
            Text(verbatim: text)
                .font(.system(size: 11.5))
                .foregroundStyle(.primary)
                .lineSpacing(2.5)
                .fixedSize(horizontal: false, vertical: true)
                .padding(DS.Space.sm)
                .frame(width: 280, alignment: .leading)
        }
        .onHover { hovering in
            if hovering && DSScrollActivityMonitor.shared.isLiveScrolling { return }
            if isHovered != hovering { isHovered = hovering }
        }
        .dsTooltip(text, id: id, preferredEdge: preferredEdge)
    }
}

/// B2 骨架屏占位条（动态响应系统减弱动态效果开关）
struct DSSkeletonBar: View {
    var width: CGFloat? = nil
    var height: CGFloat = 14
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulse = false

    var body: some View {
        let suppress = reduceMotion || DS.Motion.shouldReduceMotion
        RoundedRectangle(cornerRadius: 4, style: .continuous)
            .fill(Color.primary.opacity((!suppress && pulse) ? 0.10 : 0.06))
            .frame(width: width, height: height)
            .onAppear {
                guard !suppress else { return }
                withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) {
                    pulse = true
                }
            }
            .onChange(of: reduceMotion) { _, newVal in
                if newVal {
                    var tx = Transaction()
                    tx.disablesAnimations = true
                    withTransaction(tx) { pulse = false }
                } else if !DS.Motion.shouldReduceMotion {
                    withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) {
                        pulse = true
                    }
                }
            }
    }
}


// MARK: - macOS 26+ Adaptive Liquid Glass Controls (120Hz GPU-Friendly, Graceful Fallback on macOS 14/15)

struct DSAdaptiveGlassContainer<Content: View>: View {
    var spacing: CGFloat = 8
    @ViewBuilder let content: Content

    var body: some View {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            GlassEffectContainer(spacing: spacing) {
                content
            }
        } else {
            content
        }
        #else
        content
        #endif
    }

    /// 统一为所有可点击按钮、胶囊、菜单、开关与折叠栏挂载小手光标（macOS 15+ 原生 pointerStyle(.link) 零冲突集成 NSHostingView，旧系统回退 NSCursor）
    @ViewBuilder
    func dsPointingHand(_ enabled: Bool = true) -> some View {
        if enabled {
            if #available(macOS 15.0, *) {
                self.pointerStyle(.link)
            } else {
                self.onHover { inside in
                    if inside {
                        NSCursor.pointingHand.push()
                    } else {
                        NSCursor.pop()
                    }
                }
            }
        } else {
            self
        }
    }
}

extension View {
    @ViewBuilder
    func dsAdaptiveGlassButton(prominent: Bool = false, tint: Color? = nil) -> some View {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            if prominent {
                if let tint {
                    self.buttonStyle(.glassProminent).tint(tint)
                } else {
                    self.buttonStyle(.glassProminent)
                }
            } else {
                if let tint {
                    self.buttonStyle(.glass).tint(tint)
                } else {
                    self.buttonStyle(.glass)
                }
            }
        } else {
            if prominent {
                if let tint {
                    self.buttonStyle(.borderedProminent).tint(tint)
                } else {
                    self.buttonStyle(.borderedProminent)
                }
            } else {
                if let tint {
                    self.buttonStyle(.bordered).tint(tint)
                } else {
                    self.buttonStyle(.bordered)
                }
            }
        }
        #else
        if prominent {
            if let tint {
                self.buttonStyle(.borderedProminent).tint(tint)
            } else {
                self.buttonStyle(.borderedProminent)
            }
        } else {
            if let tint {
                self.buttonStyle(.bordered).tint(tint)
            } else {
                self.buttonStyle(.bordered)
            }
        }
        #endif
    }

    /// 统一为所有可点击按钮、胶囊、菜单、开关与折叠栏挂载小手光标（macOS 15+ 原生 pointerStyle(.link) 零冲突集成 NSHostingView，旧系统回退 NSCursor）
    @ViewBuilder
    func dsPointingHand(_ enabled: Bool = true) -> some View {
        if enabled {
            if #available(macOS 15.0, *) {
                self.pointerStyle(.link)
            } else {
                self.onHover { inside in
                    if inside {
                        NSCursor.pointingHand.push()
                    } else {
                        NSCursor.pop()
                    }
                }
            }
        } else {
            self
        }
    }
}
