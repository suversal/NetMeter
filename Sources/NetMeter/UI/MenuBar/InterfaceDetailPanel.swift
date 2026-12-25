import AppKit
import Combine
import SwiftUI

/// Popover 内可触发侧边联动子面板的悬停锚点
enum PopoverHoverAnchor: Hashable, Equatable, Sendable {
    case headerNetwork
    case insightStrip
    case rateCard
    case wifiRow
    case ethernetRow
    case localAddresses
    case pingRow
}

/// 侧边联动子面板展示的内容类型（统一承载「今日诊断详情」、「多时段网络频谱」、「网卡深层参数」、「全部 IP 明细」与「四段式链路健康 & 原生测速」）
enum PopoverFlyoutTarget: Equatable, Sendable {
    case insight
    case rateHistory
    case interface(HoveredInterfaceKind)
    case localAddresses
    case linkHealth
}

/// 协调主弹窗各触发行与侧边联动子面板的悬停、锚点坐标及无缝跨缝移入
@MainActor
final class InterfaceHoverCoordinator: ObservableObject {
    @Published private(set) var activeAnchor: PopoverHoverAnchor? = nil
    @Published private(set) var activeTarget: PopoverFlyoutTarget? = nil
    @Published fileprivate(set) var arrowEdge: HorizontalEdge = .trailing
    @Published fileprivate(set) var arrowMidY: CGFloat = 44
    @Published fileprivate(set) var maxAllowedHeight: CGFloat = 560
    @Published fileprivate(set) var isScrollClamped: Bool = false

    var onFlyoutStateChanged: (() -> Void)?
    var onDismissPopoverRequested: (() -> Void)?

    private var anchorLocalMidYMap: [PopoverHoverAnchor: CGFloat] = [:]
    private var hoveringTriggerAnchor: PopoverHoverAnchor? = nil
    private var isHoveringSidePanel: Bool = false
    private var pendingTask: Task<Void, Never>? = nil

    func toggleTrigger(anchor: PopoverHoverAnchor, target: PopoverFlyoutTarget) {
        pendingTask?.cancel()
        pendingTask = nil
        if activeAnchor == anchor && activeTarget == target {
            dismissImmediately()
        } else {
            activeAnchor = anchor
            activeTarget = target
            onFlyoutStateChanged?()
        }
    }

    func recordAnchorMidY(_ midY: CGFloat, for anchor: PopoverHoverAnchor) {
        guard midY > 0 else { return }
        let prev = anchorLocalMidYMap[anchor] ?? -100
        if abs(prev - midY) > 0.5 {
            anchorLocalMidYMap[anchor] = midY
            if activeAnchor == anchor {
                onFlyoutStateChanged?()
            }
        }
    }

    func localMidY(for anchor: PopoverHoverAnchor) -> CGFloat? {
        anchorLocalMidYMap[anchor]
    }

    func setTriggerHover(anchor: PopoverHoverAnchor, target: PopoverFlyoutTarget, hovering: Bool) {
        pendingTask?.cancel()
        pendingTask = nil

        if hovering {
            hoveringTriggerAnchor = anchor
            if activeTarget != nil {
                if activeAnchor != anchor || activeTarget != target {
                    activeAnchor = anchor
                    activeTarget = target
                    onFlyoutStateChanged?()
                }
            } else {
                pendingTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 320_000_000)
                    guard let self, !Task.isCancelled, self.hoveringTriggerAnchor == anchor else { return }
                    self.activeAnchor = anchor
                    self.activeTarget = target
                    self.onFlyoutStateChanged?()
                }
            }
        } else {
            if hoveringTriggerAnchor == anchor {
                hoveringTriggerAnchor = nil
            }
            scheduleDismissIfIdle(delayNs: 165_000_000)
        }
    }

    func setSidePanelHover(_ hovering: Bool) {
        isHoveringSidePanel = hovering
        if hovering {
            pendingTask?.cancel()
            pendingTask = nil
        } else {
            scheduleDismissIfIdle(delayNs: 135_000_000)
        }
    }

    func dismissImmediately() {
        pendingTask?.cancel()
        pendingTask = nil
        hoveringTriggerAnchor = nil
        isHoveringSidePanel = false
        isScrollClamped = false
        if activeAnchor != nil || activeTarget != nil {
            activeAnchor = nil
            activeTarget = nil
            onFlyoutStateChanged?()
        }
    }

    private func scheduleDismissIfIdle(delayNs: UInt64) {
        pendingTask?.cancel()
        pendingTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: delayNs)
            guard let self, !Task.isCancelled else { return }
            if self.hoveringTriggerAnchor == nil && !self.isHoveringSidePanel {
                self.isScrollClamped = false
                if self.activeAnchor != nil || self.activeTarget != nil {
                    self.activeAnchor = nil
                    self.activeTarget = nil
                    self.onFlyoutStateChanged?()
                }
            }
        }
    }
}

/// 带无缝侧边指向小箭头（Callout Arrow）的连续圆角气泡路径，使侧边面板在视觉上从主弹窗悬停行自然生长出来
struct FlyoutCalloutShape: Shape {
    var cornerRadius: CGFloat = 12
    var arrowEdge: HorizontalEdge = .trailing
    var arrowMidY: CGFloat = 44
    var arrowWidth: CGFloat = 6.5
    var arrowHeight: CGFloat = 13

    func path(in rect: CGRect) -> Path {
        let aw = min(arrowWidth, rect.width * 0.2)
        let bodyRect: CGRect = (arrowEdge == .trailing)
            ? CGRect(x: rect.minX, y: rect.minY, width: max(10, rect.width - aw), height: rect.height)
            : CGRect(x: rect.minX + aw, y: rect.minY, width: max(10, rect.width - aw), height: rect.height)

        let r = min(cornerRadius, min(bodyRect.width, bodyRect.height) / 2)
        let halfAH = arrowHeight / 2
        let safeArrowY = min(
            max(bodyRect.minY + r + halfAH + 3, arrowMidY),
            bodyRect.maxY - r - halfAH - 3
        )

        var p = Path()
        p.move(to: CGPoint(x: bodyRect.minX + r, y: bodyRect.minY))

        // 顶边 -> 右上角
        p.addLine(to: CGPoint(x: bodyRect.maxX - r, y: bodyRect.minY))
        p.addArc(
            center: CGPoint(x: bodyRect.maxX - r, y: bodyRect.minY + r),
            radius: r,
            startAngle: .degrees(-90),
            endAngle: .degrees(0),
            clockwise: false
        )

        // 右边（若侧边面板位于主弹窗左侧，向右伸出指向箭头）
        if arrowEdge == .trailing && bodyRect.height >= (r * 2 + arrowHeight + 8) {
            p.addLine(to: CGPoint(x: bodyRect.maxX, y: safeArrowY - halfAH))
            p.addLine(to: CGPoint(x: rect.maxX - 0.5, y: safeArrowY))
            p.addLine(to: CGPoint(x: bodyRect.maxX, y: safeArrowY + halfAH))
        }
        p.addLine(to: CGPoint(x: bodyRect.maxX, y: bodyRect.maxY - r))

        // 右下角 -> 底边
        p.addArc(
            center: CGPoint(x: bodyRect.maxX - r, y: bodyRect.maxY - r),
            radius: r,
            startAngle: .degrees(0),
            endAngle: .degrees(90),
            clockwise: false
        )
        p.addLine(to: CGPoint(x: bodyRect.minX + r, y: bodyRect.maxY))

        // 左下角 -> 左边（若侧边面板位于主弹窗右侧，向左伸出指向箭头）
        p.addArc(
            center: CGPoint(x: bodyRect.minX + r, y: bodyRect.maxY - r),
            radius: r,
            startAngle: .degrees(90),
            endAngle: .degrees(180),
            clockwise: false
        )
        if arrowEdge == .leading && bodyRect.height >= (r * 2 + arrowHeight + 8) {
            p.addLine(to: CGPoint(x: bodyRect.minX, y: safeArrowY + halfAH))
            p.addLine(to: CGPoint(x: rect.minX + 0.5, y: safeArrowY))
            p.addLine(to: CGPoint(x: bodyRect.minX, y: safeArrowY - halfAH))
        }
        p.addLine(to: CGPoint(x: bodyRect.minX, y: bodyRect.minY + r))

        // 左上角闭合
        p.addArc(
            center: CGPoint(x: bodyRect.minX + r, y: bodyRect.minY + r),
            radius: r,
            startAngle: .degrees(180),
            endAngle: .degrees(270),
            clockwise: false
        )
        p.closeSubpath()
        return p
    }
}

/// 紧贴 NSPopover 真实内容边缘的原生侧边悬浮子窗口控制器
@MainActor
final class InterfaceDetailPanelController {
    private let appState: AppState
    private let coordinator: InterfaceHoverCoordinator
    private var panel: NSPanel?
    private var hostingView: NSHostingView<AnyView>?
    private weak var attachedParentWindow: NSWindow?
    private weak var attachedContentView: NSView?
    private var diagCancellable: AnyCancellable?
    private var speedCancellable: AnyCancellable?
    private var lastFittedHeight: CGFloat = 0
    private var lastAnchorY: CGFloat = 0
    private var lastTarget: PopoverFlyoutTarget? = nil
    private var lastSpeedRunning: Bool = false
    private var lastSpeedHasResult: Bool = false
    private var lastSpeedHasError: Bool = false
    private var flyoutToken: Int = 0
    private var isFlyoutShown: Bool = false

    fileprivate static let bodyWidth: CGFloat = 268
    fileprivate static let arrowWidth: CGFloat = 0
    static var totalPanelWidth: CGFloat { bodyWidth + arrowWidth }

    static func totalPanelWidth(for target: PopoverFlyoutTarget?) -> CGFloat {
        if case .rateHistory = target {
            return 436 + arrowWidth
        }
        return totalPanelWidth
    }
    var currentPanelFrame: NSRect? { panel?.frame }
    var currentHostingView: NSView? { hostingView }

    init(appState: AppState, coordinator: InterfaceHoverCoordinator) {
        self.appState = appState
        self.coordinator = coordinator

        self.diagCancellable = appState.diagnostics.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async {
                self?.repositionIfVisible()
            }
        }
        self.speedCancellable = appState.speedTest.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async {
                guard let self else { return }
                let st = self.appState.speedTest
                let running = st.isRunning
                let hasRes = st.latestResult != nil
                let hasErr = st.errorMessage != nil
                guard running != self.lastSpeedRunning
                    || hasRes != self.lastSpeedHasResult
                    || hasErr != self.lastSpeedHasError else {
                    return
                }
                self.lastSpeedRunning = running
                self.lastSpeedHasResult = hasRes
                self.lastSpeedHasError = hasErr
                self.repositionIfVisible()
            }
        }
    }

    func syncWithCoordinator(popoverViewController: NSViewController?) {
        guard coordinator.activeTarget != nil,
              let vc = popoverViewController,
              let popoverWindow = vc.view.window,
              popoverWindow.isVisible else {
            hide(animated: true)
            return
        }

        flyoutToken &+= 1
        let targetPanel = ensurePanel()
        let wasHidden = !isFlyoutShown || !targetPanel.isVisible
        isFlyoutShown = true
        targetPanel.appearance = popoverWindow.effectiveAppearance
        hostingView?.appearance = popoverWindow.effectiveAppearance
        attachedContentView = vc.view

        layoutAndPosition(
            panel: targetPanel,
            contentView: vc.view,
            popoverWindow: popoverWindow,
            force: true,
            animated: !wasHidden
        )
        DispatchQueue.main.async { [weak self] in
            self?.repositionIfVisible()
        }

        if attachedParentWindow !== popoverWindow {
            if let oldParent = attachedParentWindow {
                oldParent.removeChildWindow(targetPanel)
            }
            popoverWindow.addChildWindow(targetPanel, ordered: .above)
            attachedParentWindow = popoverWindow
        }

        if wasHidden {
            if DS.Motion.shouldReduceMotion {
                targetPanel.alphaValue = 1
                targetPanel.orderFront(nil)
            } else {
                let endFrame = targetPanel.frame
                let slideOffset: CGFloat = (coordinator.arrowEdge == .trailing) ? 6 : -6
                let startFrame = NSRect(
                    x: endFrame.origin.x + slideOffset,
                    y: endFrame.origin.y,
                    width: endFrame.width,
                    height: endFrame.height
                )
                targetPanel.setFrame(startFrame, display: false)
                targetPanel.alphaValue = 0
                targetPanel.orderFront(nil)
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.20
                    ctx.timingFunction = DS.Motion.smoothEaseOutTimingFunction
                    targetPanel.animator().alphaValue = 1
                    targetPanel.animator().setFrame(endFrame, display: true)
                }
            }
        } else if targetPanel.alphaValue < 0.99 {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.14
                ctx.timingFunction = DS.Motion.smoothEaseOutTimingFunction
                targetPanel.animator().alphaValue = 1
            }
        }
    }

    func repositionIfVisible() {
        guard isFlyoutShown,
              coordinator.activeTarget != nil,
              let panel, panel.isVisible,
              let parent = attachedParentWindow, parent.isVisible,
              let contentView = attachedContentView else { return }
        layoutAndPosition(panel: panel, contentView: contentView, popoverWindow: parent, force: false, animated: true)
    }

    func hide(animated: Bool = true) {
        flyoutToken &+= 1
        let token = flyoutToken
        isFlyoutShown = false
        guard let panel else { return }
        lastTarget = nil

        let finishHide: @MainActor () -> Void = { [weak self, weak panel] in
            guard let self, let panel else { return }
            if let parent = self.attachedParentWindow {
                parent.removeChildWindow(panel)
                self.attachedParentWindow = nil
            }
            self.attachedContentView = nil
            if panel.isVisible {
                panel.orderOut(nil)
            }
        }

        if !animated || DS.Motion.shouldReduceMotion || !panel.isVisible {
            finishHide()
        } else {
            let curFrame = panel.frame
            let retractOffset: CGFloat = (coordinator.arrowEdge == .trailing) ? 4 : -4
            let endFrame = NSRect(
                x: curFrame.origin.x + retractOffset,
                y: curFrame.origin.y,
                width: curFrame.width,
                height: curFrame.height
            )
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.14
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().alphaValue = 0
                panel.animator().setFrame(endFrame, display: true)
            }, completionHandler: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.flyoutToken == token, !self.isFlyoutShown else { return }
                    finishHide()
                }
            })
        }
    }

    private func ensurePanel() -> NSPanel {
        if let panel { return panel }

        let w = Self.totalPanelWidth
        let p = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: w, height: 300),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.level = .popUpMenu
        p.hidesOnDeactivate = false
        p.becomesKeyOnlyIfNeeded = true
        p.collectionBehavior = [.transient, .ignoresCycle, .moveToActiveSpace]
        p.appearance = NSAppearance(named: .darkAqua)

        let root = AnyView(
            PopoverSideFlyoutView(appState: appState, coordinator: coordinator)
                .environment(\.colorScheme, .dark)
                .environment(\.liquidGlassColorScheme, .dark)
                .environment(\.liquidGlassEnabled, true)
                .environment(\.liquidGlassActive, true)
        )
        let hv = NSHostingView(rootView: root)
        hv.sizingOptions = [.intrinsicContentSize]
        hv.wantsLayer = true
        hv.layer?.backgroundColor = NSColor.clear.cgColor
        hv.frame = NSRect(x: 0, y: 0, width: w, height: 260)
        p.contentView = hv

        self.hostingView = hv
        self.panel = p
        return p
    }

    private func layoutAndPosition(panel: NSPanel, contentView: NSView, popoverWindow: NSWindow, force: Bool = false, animated: Bool = false) {
        guard let hv = hostingView else { return }

        // 计算主弹窗真实可见内容区在屏幕坐标系中的精确矩形（剥离 NSPopoverWindow 约 13pt 透明阴影外框，彻底消除割裂感间距）
        let boundsInWin = contentView.convert(contentView.bounds, to: nil)
        let visiblePopRect = popoverWindow.convertToScreen(boundsInWin)
        let screenFrame = popoverWindow.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        let totalW = Self.totalPanelWidth(for: coordinator.activeTarget)
        let maxAllowedH = max(220, min(visiblePopRect.height, screenFrame.height - 24))

        // 计算当前触发行在屏幕坐标系中的精确垂直中心 Y
        let anchor = coordinator.activeAnchor ?? .wifiRow
        let fallbackLocalY: CGFloat = {
            switch anchor {
            case .headerNetwork: return 20
            case .insightStrip: return 65
            case .rateCard: return 155
            case .wifiRow: return 290
            case .ethernetRow: return 312
            case .localAddresses: return 372
            case .pingRow: return 395
            }
        }()
        let localMidY = coordinator.localMidY(for: anchor) ?? fallbackLocalY
        let anchorScreenY = visiblePopRect.maxY - localMidY

        // 测量内容真实固有高度（若上一状态启用了滚动限高，先还原以测得纯内容真实高度，彻底杜绝 ViewThatFits 把 maxAllowedHeight 当作最小高度撑出大片空白）
        if coordinator.isScrollClamped {
            coordinator.isScrollClamped = false
        }
        hv.invalidateIntrinsicContentSize()
        hv.layoutSubtreeIfNeeded()
        let fitting = hv.fittingSize

        let naturalH = ceil(fitting.height)
        let needsScroll = naturalH > (maxAllowedH + 1.0)
        let targetH = needsScroll ? maxAllowedH : max(116, naturalH)

        if abs(coordinator.maxAllowedHeight - maxAllowedH) > 1.0 {
            coordinator.maxAllowedHeight = maxAllowedH
        }
        if coordinator.isScrollClamped != needsScroll {
            coordinator.isScrollClamped = needsScroll
            hv.invalidateIntrinsicContentSize()
            hv.layoutSubtreeIfNeeded()
        }

        if !force,
           panel.isVisible,
           coordinator.activeTarget == lastTarget,
           abs(targetH - lastFittedHeight) <= 0.5,
           abs(anchorScreenY - lastAnchorY) <= 0.5 {
            return
        }
        lastTarget = coordinator.activeTarget
        lastFittedHeight = targetH
        lastAnchorY = anchorScreenY

        let targetSize = NSSize(width: totalW, height: targetH)

        // 与右侧悬浮液态玻璃模块保持一致的 6pt 呼吸微缝；若左右空间局促，优先选择空余更大的一侧以防覆盖主弹窗悬停行
        let tipGap: CGFloat = 6.0
        let leftRoom = visiblePopRect.minX - screenFrame.minX
        let rightRoom = screenFrame.maxX - visiblePopRect.maxX
        let placeOnLeft = (leftRoom >= totalW + tipGap + 6) || (leftRoom >= rightRoom)
        let finalX: CGFloat = placeOnLeft
            ? max(screenFrame.minX + 6, visiblePopRect.minX - totalW - tipGap)
            : min(screenFrame.maxX - totalW - 6, visiblePopRect.maxX + tipGap)
        let desiredArrowEdge: HorizontalEdge = placeOnLeft ? .trailing : .leading

        // 垂直对齐策略：顶部触发项与主弹窗顶对齐，中部触发项围绕悬停行就近居中，且保证指向箭头始终落在面板圆角安全区内
        let arrowSafeInset: CGFloat = 22.0
        let preferredOriginY: CGFloat = {
            switch anchor {
            case .headerNetwork:
                return visiblePopRect.maxY - targetH
            case .insightStrip:
                return min(visiblePopRect.maxY - targetH, anchorScreenY + 34 - targetH)
            case .rateCard, .wifiRow, .ethernetRow, .localAddresses, .pingRow:
                return anchorScreenY - targetH * 0.5
            }
        }()

        let arrowMinOriginY = anchorScreenY + arrowSafeInset - targetH
        let arrowMaxOriginY = anchorScreenY - arrowSafeInset
        let minOriginY = max(screenFrame.minY + 8, max(visiblePopRect.minY, arrowMinOriginY))
        let maxOriginY = min(screenFrame.maxY - targetH - 8, min(visiblePopRect.maxY - targetH + 4, arrowMaxOriginY))
        let finalY: CGFloat
        if minOriginY <= maxOriginY {
            finalY = min(max(preferredOriginY, minOriginY), maxOriginY)
        } else {
            let clampedArrowY = min(max(preferredOriginY, arrowMinOriginY), arrowMaxOriginY)
            finalY = min(max(clampedArrowY, screenFrame.minY + 8), screenFrame.maxY - targetH - 8)
        }

        // 反算指向箭头在侧边面板顶向下 SwiftUI 坐标系中的精确 Y
        let panelTopScreenY = finalY + targetH
        let computedArrowMidY = panelTopScreenY - anchorScreenY

        if coordinator.arrowEdge != desiredArrowEdge {
            coordinator.arrowEdge = desiredArrowEdge
        }
        if abs(coordinator.arrowMidY - computedArrowMidY) > 0.5 {
            coordinator.arrowMidY = computedArrowMidY
        }

        let newFrame = NSRect(origin: NSPoint(x: round(finalX), y: round(finalY)), size: targetSize)
        if panel.frame != newFrame || hv.frame.size != targetSize {
            if animated && !DS.Motion.shouldReduceMotion && panel.isVisible {
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.20
                    ctx.timingFunction = DS.Motion.smoothEaseOutTimingFunction
                    panel.animator().setFrame(newFrame, display: true)
                }
            } else {
                panel.setFrame(newFrame, display: true)
            }
            hv.frame = NSRect(origin: .zero, size: targetSize)
            hv.layoutSubtreeIfNeeded()
        }
    }
}

/// 同源 `.popover` 毛玻璃侧边联动子面板（支持「今日上行诊断详情」与「iStat 网卡深层参数」双模式）
struct PopoverSideFlyoutView: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var diagnostics: NetworkDiagnosticsService
    @ObservedObject var coordinator: InterfaceHoverCoordinator

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dsBandwidthUnit) private var dsBandwidthUnit
    @State private var copiedTag: String? = nil
    @State private var copyResetTask: Task<Void, Never>? = nil

    init(appState: AppState, coordinator: InterfaceHoverCoordinator) {
        self.appState = appState
        self._diagnostics = ObservedObject(wrappedValue: appState.diagnostics)
        self.coordinator = coordinator
    }

    private var activeTarget: PopoverFlyoutTarget {
        coordinator.activeTarget ?? .interface(appState.diagnostics.primaryInterfaceKind)
    }

    private var rimBorderColor: Color {
        switch activeTarget {
        case .insight:
            return appState.dailyInsight.level.color.opacity(colorScheme == .dark ? 0.42 : 0.34)
        case .rateHistory:
            return DS.Colors.download.opacity(colorScheme == .dark ? 0.42 : 0.34)
        case .linkHealth:
            return appState.diagnostics.linkHealth.overallLevel.color.opacity(colorScheme == .dark ? 0.42 : 0.34)
        case .interface(let kind):
            let connected = appState.diagnostics.detail(for: kind).isConnected
            let tint = connected ? DS.Colors.statusNormal : DS.Colors.download
            return tint.opacity(colorScheme == .dark ? 0.40 : 0.32)
        case .localAddresses:
            return DS.Colors.download.opacity(colorScheme == .dark ? 0.40 : 0.32)
        }
    }

    var body: some View {
        let shellShape = RoundedRectangle(cornerRadius: DS.Glass.Radius.xxxxl, style: .continuous)

        let innerBody = Group {
            switch activeTarget {
            case .insight:
                insightDetailBody
            case .rateHistory:
                PopoverRateHistoryFlyoutView(appState: appState, live: appState.live)
            case .interface(let kind):
                interfaceDetailBody(appState.diagnostics.detail(for: kind))
            case .localAddresses:
                localAddressesDetailBody
            case .linkHealth:
                linkHealthAndSpeedTestBody
            }
        }

        let paddedInnerBody = innerBody
            .padding(12)
            .frame(width: InterfaceDetailPanelController.totalPanelWidth(for: activeTarget), alignment: .topLeading)
            .fixedSize(horizontal: false, vertical: true)

        DSInstantTooltipHost(coordinateSpaceName: "flyoutTooltipSpace") {
            Group {
                if coordinator.isScrollClamped {
                    ScrollView(.vertical, showsIndicators: true) {
                        paddedInnerBody
                    }
                    .frame(
                        width: InterfaceDetailPanelController.totalPanelWidth(for: activeTarget),
                        height: max(220, coordinator.maxAllowedHeight),
                        alignment: .top
                    )
                } else {
                    paddedInnerBody
                }
            }
            .frame(width: InterfaceDetailPanelController.totalPanelWidth(for: activeTarget), alignment: .top)
            .liquidGlassModule(in: shellShape, curve: .unifiedShell)
            .animation(DS.Motion.disclosure, value: activeTarget)
            .onHover { hovering in
                coordinator.setSidePanelHover(hovering)
            }
            .onDisappear {
                copyResetTask?.cancel()
                copyResetTask = nil
            }
        }
        .environment(\.dsPalette, appState.settings.accentPalette)
        .environment(\.dsBandwidthUnit, appState.settings.bandwidthUnit)
    }

    // MARK: - 模式 A：今日上行诊断详情悬浮面板

    private var insightDetailBody: some View {
        let insight = appState.dailyInsight
        let today = appState.todayBucket

        return VStack(alignment: .leading, spacing: 6) {
            // 1. 诊断结论摘要组
            flyoutGroup {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        DSStatusBadge(level: insight.level)
                        Text("今日流量洞察")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer(minLength: 2)
                        Button {
                            coordinator.onDismissPopoverRequested?()
                            appState.openDashboard(section: .overview)
                        } label: {
                            Text("概览 ›")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(DS.Colors.download)
                        }
                        .buttonStyle(.plain)
                        .dsPointingHand()
                    }

                    Text(verbatim: insight.headline)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineSpacing(2.5)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)

                    Divider().opacity(0.55)

                    HStack(spacing: 8) {
                        miniStatPill(
                            title: "今日公网 ↑",
                            value: Fmt.bytes(today.wanUp),
                            tint: DS.Colors.upload
                        )
                        miniStatPill(
                            title: "近 7 日日均",
                            value: insight.avg7DayWanUp > 0 ? Fmt.bytes(insight.avg7DayWanUp) : "统计中",
                            tint: .secondary
                        )
                        miniStatPill(
                            title: "空闲上传",
                            value: Fmt.bytes(today.idleWanUp),
                            tint: today.idleWanUp >= 200_000_000 ? DS.Colors.statusNotice : .secondary
                        )
                    }
                }
            }

            // 2. 进行中的突发上传告警（若存在）
            if let ongoing = appState.ongoingEvent {
                Button {
                    coordinator.onDismissPopoverRequested?()
                    appState.openDashboard(section: .events)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "bolt.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(DS.Colors.statusAnomaly)
                        Text(verbatim: "持续高上传进行中 · 已传 \(Fmt.bytes(ongoing.totalWanUp))")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(DS.Colors.statusAnomaly)
                            .lineLimit(1)
                        Spacer(minLength: 2)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 8.5, weight: .bold))
                            .foregroundStyle(DS.Colors.statusAnomaly.opacity(0.8))
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .background(DS.Colors.statusAnomaly.opacity(0.13), in: RoundedRectangle(cornerRadius: 8.5, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                            .strokeBorder(DS.Colors.statusAnomaly.opacity(0.32), lineWidth: 0.8)
                    )
                }
                .buttonStyle(.plain)
                .dsPointingHand()
            }

            // 3. 逐项评估规则明细组
            if !insight.items.isEmpty {
                flyoutGroup {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("诊断明细")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(DS.Colors.download)

                        ForEach(Array(insight.items.enumerated()), id: \.element.id) { idx, item in
                            if idx > 0 {
                                Divider().opacity(0.45)
                            }
                            HStack(alignment: .top, spacing: 6) {
                                DSStatusDot(level: item.level, size: 6)
                                    .padding(.top, 4)
                                VStack(alignment: .leading, spacing: 1.5) {
                                    Text(verbatim: item.title)
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundStyle(.primary.opacity(0.92))
                                        .fixedSize(horizontal: false, vertical: true)
                                    Text(verbatim: item.detail)
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(.secondary)
                                        .lineSpacing(1.8)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                Spacer(minLength: 0)
                            }
                        }
                    }
                }
            }

            // 4. 底部快捷跳转提示
            Button {
                coordinator.onDismissPopoverRequested?()
                appState.openDashboard(section: .overview)
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.up.right.square")
                        .font(.system(size: 9.5))
                    Text("在主窗口中查看完整趋势")
                        .font(.system(size: 9.5, weight: .medium))
                        .lineLimit(1)
                    Spacer(minLength: 0)
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal, 4)
                .padding(.top, 1)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .dsPointingHand()
        }
    }

    private func miniStatPill(title: String, value: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 1.5) {
            Text(verbatim: title)
                .font(.system(size: 9))
                .foregroundStyle(.tertiary)
                .lineLimit(1)
            Text(verbatim: value)
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(tint)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - 模式 D：外网双栈与本机全部网卡地址明细

    private var localAddressesDetailBody: some View {
        let diag = appState.diagnostics
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "network")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(DS.Colors.download)
                Text("外网双栈与本机全部地址")
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
                Text("点击任意地址复制")
                    .font(.system(size: 9))
                    .foregroundStyle(.tertiary)
            }

            Divider().opacity(0.6)

            VStack(alignment: .leading, spacing: 4) {
                Text("公网出口双栈")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.secondary)

                flyoutIPCopyRow(
                    badgeTitle: "直连公网 IPv4",
                    badgeTint: DS.Colors.upload,
                    geoText: diag.directGeoBadge?.displayText ?? "",
                    rawIP: diag.directPublicIP,
                    tag: "fly_direct_v4"
                )

                if !diag.directPublicIPv6.isEmpty {
                    flyoutIPCopyRow(
                        badgeTitle: "直连公网 IPv6",
                        badgeTint: DS.Colors.upload,
                        geoText: diag.directGeoBadgeV6?.displayText ?? "",
                        rawIP: diag.directPublicIPv6,
                        tag: "fly_direct_v6"
                    )
                }

                flyoutIPCopyRow(
                    badgeTitle: diag.detectedProxyModeLabel != nil ? "代理出口 IPv4 (\(diag.detectedProxyModeLabel!))" : "代理出口 IPv4",
                    badgeTint: DS.Colors.download,
                    geoText: diag.proxyGeoBadge?.displayText ?? "",
                    rawIP: diag.proxyPublicIP,
                    tag: "fly_proxy_v4"
                )

                if !diag.proxyPublicIPv6.isEmpty {
                    flyoutIPCopyRow(
                        badgeTitle: "代理出口 IPv6",
                        badgeTint: DS.Colors.download,
                        geoText: diag.proxyGeoBadgeV6?.displayText ?? "",
                        rawIP: diag.proxyPublicIPv6,
                        tag: "fly_proxy_v6"
                    )
                }
            }

            Divider().opacity(0.6)

            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: "本机物理网卡地址（共 \(diag.localAddresses.count) 个）")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.secondary)

                if diag.localAddresses.isEmpty {
                    Text("未检测到活动物理网卡地址")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                } else {
                    ForEach(diag.localAddresses) { item in
                        flyoutIPCopyRow(
                            badgeTitle: "\(item.interfaceLabel) · \(item.kindBadge)",
                            badgeTint: item.isPublic ? DS.Colors.statusNormal : (item.isIPv6 ? DS.Colors.lan : .secondary),
                            geoText: item.flag,
                            rawIP: item.address,
                            tag: "fly_loc_\(item.id)"
                        )
                    }
                }
            }
        }
    }

    private func flyoutIPCopyRow(badgeTitle: String, badgeTint: Color, geoText: String, rawIP: String, tag: String) -> some View {
        let masked = appState.settings.maskPublicIPs
        let isCopied = (copiedTag == tag)
        let canCopy = !rawIP.isEmpty && rawIP != "—" && !rawIP.contains("中") && !rawIP.contains("未开启") && !rawIP.contains("失败") && !rawIP.contains("超时")
        let shown = isCopied ? "已复制 ✓" : Fmt.maskIP(rawIP, masked: masked)

        return HStack(spacing: 6) {
            Text(verbatim: badgeTitle)
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(badgeTint)
                .padding(.horizontal, 5)
                .padding(.vertical, 1.5)
                .background(badgeTint.opacity(0.12), in: Capsule())

            if !geoText.isEmpty {
                Text(verbatim: geoText)
                    .font(.system(size: 9.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            Button {
                guard canCopy else { return }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(rawIP, forType: .string)
                copiedTag = tag
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
                    if copiedTag == tag { copiedTag = nil }
                }
            } label: {
                Text(verbatim: shown)
                    .font(.system(size: 10, design: .monospaced))
                    .monospacedDigit()
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(isCopied ? DS.Colors.statusNormal : .primary)
            }
            .buttonStyle(.plain)
            .dsPointingHand()
            .disabled(!canCopy)
        }
        .padding(.vertical, 1)
    }

    // MARK: - 模式 C：网络质量诊断 + 带宽与延迟测速面板

    private var linkHealthAndSpeedTestBody: some View {
        let diag = appState.diagnostics
        let h = diag.linkHealth
        let st = appState.speedTest
        let primaryBSD = diag.detail(for: diag.primaryInterfaceKind).bsdName
        let isSnapCopied = (copiedTag == "diag_md_snap")

        return VStack(alignment: .leading, spacing: 6) {
            // 1. 0–100 综合健康度评分与一句话归因
            flyoutGroup {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        DSStatusBadge(level: h.overallLevel, customText: "网络评分 \(h.score)")
                        Text("网络质量诊断")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 2)
                        Button {
                            diag.refreshLinkHealthAsync()
                        } label: {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .dsPointingHand()
                        .accessibilityLabel("刷新网络质量诊断")
                        .dsTooltip("重新检测链路健康度", id: "flyout_refresh_health", preferredEdge: .bottom)
                    }

                    Text(verbatim: h.summaryLabel)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.primary.opacity(0.92))
                        .fixedSize(horizontal: false, vertical: true)

                    if h.captivePortalDetected {
                        HStack(spacing: 4) {
                            Image(systemName: "exclamationmark.lock.fill")
                                .font(.system(size: 9.5))
                            Text("当前 Wi‑Fi 需要在浏览器中完成登录认证")
                                .font(.system(size: 10, weight: .semibold))
                        }
                        .foregroundStyle(DS.Colors.statusNotice)
                        .padding(.top, 1)
                    }
                }
            }

            // 2. 四段式连接状态（本地连接 -> 路由器 -> 互联网 -> DNS 解析）
            flyoutGroup {
                VStack(alignment: .leading, spacing: 4) {
                    Text("连接状态")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(DS.Colors.download)

                    hopStatusRow(h.physicalHop)
                    hopStatusRow(h.gatewayHop)
                    hopStatusRow(h.internetHop)
                    hopStatusRow(h.dnsHop)
                }
            }

            // 3. 连续延迟 · 网络抖动 · 丢包率
            flyoutGroup {
                HStack(spacing: 8) {
                    miniStatPill(
                        title: "当前延迟",
                        value: diag.latestPingMs != nil ? String(format: "%.1f ms", diag.latestPingMs!) : (diag.pingTimedOut ? "超时" : "—"),
                        tint: diag.pingTimedOut ? DS.Colors.statusAnomaly : .primary
                    )
                    miniStatPill(
                        title: "网络抖动",
                        value: diag.jitterMs != nil ? String(format: "%.1f ms", diag.jitterMs!) : "测量中",
                        tint: (diag.jitterMs ?? 0) > 20 ? DS.Colors.statusNotice : .secondary
                    )
                    miniStatPill(
                        title: "丢包率",
                        value: String(format: "%.0f%%", diag.packetLossPercent),
                        tint: diag.packetLossPercent > 0 ? DS.Colors.statusAnomaly : DS.Colors.statusNormal
                    )
                }
            }

            // 4. 带宽与延迟测速
            flyoutGroup {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 5) {
                        Text("带宽与延迟测速")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(DS.Colors.download)
                        Spacer()
                        if st.isRunning {
                            Button("停止") {
                                st.cancelTest()
                            }
                            .buttonStyle(.plain)
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(DS.Colors.statusAnomaly)
                            .padding(.horizontal, 6.5)
                            .padding(.vertical, 2)
                            .background(DS.Colors.statusAnomaly.opacity(0.14), in: Capsule())
                            .dsPointingHand()
                        } else if appState.isHotspotActive {
                            Text("热点已禁用快捷测速")
                                .font(.system(size: 9.5, weight: .medium))
                                .foregroundStyle(DS.Colors.statusNotice)
                                .padding(.horizontal, 6.5)
                                .padding(.vertical, 2)
                                .background(DS.Colors.statusNotice.opacity(0.14), in: Capsule())
                        } else {
                            Button {
                                st.startTest(preferredPhysicalBSD: primaryBSD)
                            } label: {
                                HStack(spacing: 3) {
                                    Image(systemName: "bolt.horizontal.fill")
                                        .font(.system(size: 8.5))
                                    Text(st.latestResult == nil ? "立即测速" : "重新测速")
                                        .font(.system(size: 9.5, weight: .semibold))
                                }
                                .foregroundStyle(.white)
                                .padding(.horizontal, 7.5)
                                .padding(.vertical, 2.5)
                                .background(DS.Colors.downloadGradient, in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .dsPointingHand()
                        }
                    }

                    if st.isRunning {
                        ProgressView(value: st.progressFraction)
                            .tint(DS.Colors.download)
                            .controlSize(.small)
                        Text(verbatim: primaryBSD.isEmpty ? "正在测试带宽与负载延迟…" : "正在通过 \(primaryBSD) 测试真实带宽…")
                            .font(.system(size: 9.5))
                            .foregroundStyle(.secondary)
                    } else if let err = st.errorMessage {
                        Text(verbatim: err)
                            .font(.system(size: 9.5))
                            .foregroundStyle(DS.Colors.statusNotice)
                            .lineLimit(2)
                    } else if let res = st.latestResult {
                        let dlFmt = Fmt.primaryAndSecondaryRate(res.downloadBytesPerSec, unit: dsBandwidthUnit)
                        let ulFmt = Fmt.primaryAndSecondaryRate(res.uploadBytesPerSec, unit: dsBandwidthUnit)
                        HStack(spacing: 8) {
                            miniStatPill(title: "下载带宽", value: dlFmt.primary, tint: DS.Colors.download)
                            miniStatPill(title: "上传带宽", value: ulFmt.primary, tint: DS.Colors.upload)
                            miniStatPill(title: "负载响应", value: "\(res.responsivenessRPM) RPM", tint: res.level.color)
                        }
                        Text(verbatim: "\(res.bufferbloatGrade) — \(res.adviceText)")
                            .font(.system(size: 9.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    } else {
                        Text("测试当前网络的上下行带宽与满载延迟表现")
                            .font(.system(size: 9.5))
                            .foregroundStyle(.tertiary)
                    }
                }
            }

            // 5. 复制网络诊断信息
            Button {
                _ = NetworkDiagnosticsService.copyDiagnosticSnapshotToClipboard(appState: appState)
                copiedTag = "diag_md_snap"
                copyResetTask?.cancel()
                copyResetTask = Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 1_400_000_000)
                    guard !Task.isCancelled else { return }
                    copiedTag = nil
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: isSnapCopied ? "checkmark.circle.fill" : "doc.on.clipboard")
                        .font(.system(size: 10))
                    Text(isSnapCopied ? "已复制网络诊断信息" : "复制网络诊断信息")
                        .font(.system(size: 10, weight: .medium))
                        .lineLimit(1)
                    Spacer(minLength: 0)
                }
                .foregroundStyle(isSnapCopied ? DS.Colors.statusNormal : DS.Colors.download)
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .dsPointingHand()
        }
    }

    private func hopStatusRow(_ hop: LinkHopMetric) -> some View {
        let maskedDetail = Fmt.maskIP(hop.detail, masked: appState.settings.maskPublicIPs)
        return HStack(spacing: 6) {
            DSStatusDot(level: hop.level, size: 6)
            Text(verbatim: hop.title)
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: 4)
            Text(verbatim: maskedDetail)
                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(hop.level == .normal ? .primary : hop.level.color)
                .lineLimit(1)
        }
        .frame(height: 15)
    }

    // MARK: - 模式 B：iStat 风格网络接口深层参数面板

    private func interfaceDetailBody(_ d: NetworkInterfaceDetail) -> some View {
        let masked = appState.settings.maskPublicIPs

        return VStack(alignment: .leading, spacing: 6) {
            interfaceSectionGroup(d, masked: masked)

            if d.kind == .wifi {
                wifiSectionGroup(d, masked: masked)
            } else {
                ethernetSectionGroup(d)
            }

            ipAddressesSectionGroup(d, masked: masked)

            if !d.ipv4Address.isEmpty || !d.subnetMask.isEmpty || !d.routerIP.isEmpty || !d.dnsServers.isEmpty {
                ipv4RoutingSectionGroup(d, masked: masked)
            }

            if !appState.diagnostics.activeTunnels.isEmpty {
                activeTunnelsSectionGroup(masked: masked)
            }
        }
    }

    /// 轻量无阴影内嵌分组底板（与主弹窗卡片同色温、无厚重嵌套黑框）
    private func flyoutGroup<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        let inner = content()
        return LiquidGlassInsetCard(cornerRadius: DS.Glass.Radius.lg, padding: 8.5) {
            inner
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: - 接口分组

    private func interfaceSectionGroup(_ d: NetworkInterfaceDetail, masked: Bool) -> some View {
        flyoutGroup {
            VStack(alignment: .leading, spacing: 3.5) {
                HStack(spacing: 4) {
                    Text("接口")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(DS.Colors.download)

                    Spacer()

                    Button {
                        appState.settings.maskPublicIPs.toggle()
                    } label: {
                        Image(systemName: masked ? "eye.slash" : "eye")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.secondary)
                            .frame(width: 18, height: 15)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .dsPointingHand()
                    .accessibilityLabel(masked ? "显示完整地址" : "隐藏部分地址")
                    .dsTooltip(masked ? "显示完整 IP 与 MAC 地址" : "隐藏部分 IP、MAC 与 Wi‑Fi 名称", id: "flyout_mask_btn", preferredEdge: .bottom)
                }

                kvCopyRow(
                    label: "接口名称",
                    displayValue: d.bsdName.isEmpty ? "—" : d.bsdName,
                    rawCopyValue: d.bsdName,
                    tag: "if_bsd"
                )

                if !d.hardwarePortName.isEmpty && d.hardwarePortName != "Wi‑Fi" && d.hardwarePortName != "Wi-Fi" {
                    kvStaticRow(label: "硬件端口", value: d.hardwarePortName)
                }

                kvCopyRow(
                    label: "MAC 地址",
                    displayValue: d.macAddress.isEmpty ? "—" : Fmt.maskMAC(d.macAddress, masked: masked),
                    rawCopyValue: d.macAddress,
                    tag: "if_mac"
                )

                if d.mtu > 0 {
                    kvStaticRow(label: "MTU", value: "\(d.mtu)")
                }
            }
        }
    }

    // MARK: - Wi-Fi 射频分组

    private func wifiSectionGroup(_ d: NetworkInterfaceDetail, masked: Bool) -> some View {
        let radio = d.wifiDetail ?? WiFiRadioDetail()
        let badgeLabel: String = {
            guard d.isConnected else {
                return radio.powerOn ? "未连接" : "已关闭"
            }
            if !radio.ssid.isEmpty { return Fmt.maskSSID(radio.ssid, masked: masked) }
            if appState.networkSummary.isWiFi,
               let locSSID = appState.activeLocation?.ssid, !locSSID.isEmpty {
                return Fmt.maskSSID(locSSID, masked: masked)
            }
            return "已连接"
        }()

        return flyoutGroup {
            VStack(alignment: .leading, spacing: 3.5) {
                HStack(spacing: 5) {
                    Text("Wi‑Fi")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(DS.Colors.download)

                    Spacer(minLength: 4)

                    statusCapsule(connected: d.isConnected, text: badgeLabel)
                }

                if d.isConnected || !radio.phyModeText.isEmpty || radio.rssiDbm != nil {
                    if !radio.phyModeText.isEmpty {
                        kvStaticRow(label: "模式", value: radio.phyModeText)
                    }
                    if !radio.txRateText.isEmpty {
                        kvStaticRow(label: "传输速率", value: radio.txRateText)
                    }
                    if let rssi = radio.rssiDbm {
                        kvStaticRow(
                            label: "RSSI",
                            value: "\(rssi) dBm",
                            valueColor: rssi >= -60 ? DS.Colors.statusNormal : (rssi >= -72 ? .primary : DS.Colors.statusNotice)
                        )
                    }
                    if let noise = radio.noiseDbm {
                        kvStaticRow(label: "噪音", value: "\(noise) dBm")
                    }
                    if let snr = radio.snrDb {
                        kvStaticRow(label: "SNR", value: "\(snr) dB")
                    }
                    if !radio.channelText.isEmpty {
                        kvStaticRow(label: "频段", value: radio.channelText)
                    }
                    if !radio.securityText.isEmpty {
                        kvStaticRow(label: "安全性", value: radio.securityText)
                    }
                } else {
                    Text(radio.powerOn ? "未连接 Wi‑Fi 网络" : "Wi‑Fi 已关闭")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.tertiary)
                        .padding(.top, 1)
                }
            }
        }
    }

    // MARK: - 以太网链路分组

    private func ethernetSectionGroup(_ d: NetworkInterfaceDetail) -> some View {
        flyoutGroup {
            VStack(alignment: .leading, spacing: 3.5) {
                HStack(spacing: 5) {
                    Text("以太网")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(DS.Colors.download)

                    Spacer(minLength: 4)

                    statusCapsule(
                        connected: d.isConnected,
                        text: d.isConnected ? "已连接" : (d.bsdName.isEmpty ? "未接入" : "未连接")
                    )
                }

                if d.bsdName.isEmpty {
                    Text("未检测到以太网接口")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.tertiary)
                        .padding(.top, 1)
                } else {
                    kvStaticRow(
                        label: "传输速率",
                        value: d.linkSpeedText.isEmpty ? (d.isConnected ? "自动协商" : "—") : d.linkSpeedText
                    )
                    kvStaticRow(
                        label: "连接状态",
                        value: d.isConnected ? "已连接 · 全双工" : "未接入网线"
                    )
                }
            }
        }
    }

    // MARK: - IP 地址分组

    private func ipAddressesSectionGroup(_ d: NetworkInterfaceDetail, masked: Bool) -> some View {
        flyoutGroup {
            VStack(alignment: .leading, spacing: 3.5) {
                HStack {
                    Text("IP 地址")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(DS.Colors.download)
                    Spacer()
                    if !d.ipv4Address.isEmpty || !d.ipv6Addresses.isEmpty {
                        Text("点击复制")
                            .font(.system(size: 8.5))
                            .foregroundStyle(.tertiary)
                    }
                }

                if d.ipv4Address.isEmpty && d.ipv6Addresses.isEmpty {
                    Text("未分配 IP 地址")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.tertiary)
                } else {
                    if !d.ipv4Address.isEmpty {
                        standaloneCopyLine(
                            displayText: Fmt.maskIP(d.ipv4Address, masked: masked),
                            rawValue: d.ipv4Address,
                            badge: nil,
                            tag: "ip_v4"
                        )
                    }

                    ForEach(d.ipv6Addresses.prefix(2)) { v6 in
                        standaloneCopyLine(
                            displayText: Fmt.maskIP(v6.address, masked: masked),
                            rawValue: v6.address,
                            badge: v6.isPublic ? "公网 IPv6" : "内网 IPv6",
                            tag: "ip_v6_\(v6.id)"
                        )
                    }
                }
            }
        }
    }

    // MARK: - IPv4 路由与 DNS 分组

    private func ipv4RoutingSectionGroup(_ d: NetworkInterfaceDetail, masked: Bool) -> some View {
        flyoutGroup {
            VStack(alignment: .leading, spacing: 3.5) {
                Text("IPv4")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(DS.Colors.download)

                if !d.subnetMask.isEmpty {
                    kvCopyRow(
                        label: "子网掩码",
                        displayValue: d.subnetMask,
                        rawCopyValue: d.subnetMask,
                        tag: "v4_mask"
                    )
                }

                if !d.routerIP.isEmpty {
                    kvCopyRow(
                        label: "路由器",
                        displayValue: Fmt.maskIP(d.routerIP, masked: masked),
                        rawCopyValue: d.routerIP,
                        tag: "v4_router"
                    )
                }

                if !d.dnsServers.isEmpty {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text("DNS")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 4)
                        VStack(alignment: .trailing, spacing: 2) {
                            ForEach(Array(d.dnsServers.prefix(3).enumerated()), id: \.offset) { idx, dns in
                                inlineCopyValueButton(
                                    displayText: Fmt.maskIP(dns, masked: masked),
                                    rawValue: dns,
                                    tag: "v4_dns_\(idx)"
                                )
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - 活跃虚拟隧道分组

    private func activeTunnelsSectionGroup(masked: Bool) -> some View {
        flyoutGroup {
            VStack(alignment: .leading, spacing: 3.5) {
                Text("虚拟隧道")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(DS.Colors.download)

                ForEach(appState.diagnostics.activeTunnels.prefix(2)) { tun in
                    let ip = !tun.ipv4.isEmpty ? tun.ipv4 : tun.ipv6
                    kvCopyRow(
                        label: "\(tun.displayName) (\(tun.bsdName))",
                        displayValue: Fmt.maskIP(ip, masked: masked),
                        rawCopyValue: ip,
                        tag: "tun_\(tun.bsdName)"
                    )
                }
            }
        }
    }

    // MARK: - 紧凑行与胶囊组件（修复胶囊贪婪撑宽问题）

    private func statusCapsule(connected: Bool, text: String) -> some View {
        let tint = connected ? DS.Colors.statusNormal : Color.secondary
        return HStack(spacing: 4) {
            Circle()
                .fill(tint)
                .frame(width: 5.5, height: 5.5)
            Text(verbatim: text)
                .font(.system(size: 9.5, weight: .medium))
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .foregroundStyle(connected ? Color.primary.opacity(0.92) : Color.secondary)
        .padding(.horizontal, 6.5)
        .padding(.vertical, 1.5)
        .background(tint.opacity(connected ? 0.14 : 0.08), in: Capsule())
        .fixedSize(horizontal: true, vertical: false)
    }

    private func kvStaticRow(label: String, value: String, valueColor: Color = .primary) -> some View {
        HStack(spacing: 6) {
            Text(verbatim: label)
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: 4)
            Text(verbatim: value)
                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(valueColor)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(height: 14.5)
    }

    private func kvCopyRow(label: String, displayValue: String, rawCopyValue: String, tag: String) -> some View {
        HStack(spacing: 6) {
            Text(verbatim: label)
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: 4)
            inlineCopyValueButton(displayText: displayValue, rawValue: rawCopyValue, tag: tag)
        }
        .frame(height: 14.5)
    }

    private func standaloneCopyLine(displayText: String, rawValue: String, badge: String?, tag: String) -> some View {
        let isCopied = (copiedTag == tag)
        let canCopy = !rawValue.isEmpty && rawValue != "—"

        return Button {
            guard canCopy else { return }
            copyToClipboard(rawValue, tag: tag)
        } label: {
            HStack(spacing: 5) {
                Text(verbatim: isCopied ? "已复制 ✓" : displayText)
                    .font(.system(size: 10.5, weight: isCopied ? .semibold : .medium, design: .monospaced))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.72)
                    .foregroundStyle(isCopied ? DS.Colors.statusNormal : .primary)

                Spacer(minLength: 2)

                if let badge, !isCopied {
                    Text(verbatim: badge)
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(DS.Colors.lan)
                        .padding(.horizontal, 4.5)
                        .padding(.vertical, 0.5)
                        .background(DS.Colors.lan.opacity(0.13), in: Capsule())
                        .fixedSize()
                }
            }
            .frame(minHeight: 14.5)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .dsPointingHand(canCopy)
    }

    private func inlineCopyValueButton(displayText: String, rawValue: String, tag: String) -> some View {
        let isCopied = (copiedTag == tag)
        let canCopy = !rawValue.isEmpty && rawValue != "—"

        return Button {
            guard canCopy else { return }
            copyToClipboard(rawValue, tag: tag)
        } label: {
            Text(verbatim: isCopied ? "已复制 ✓" : displayText)
                .font(.system(size: 10.5, weight: isCopied ? .semibold : .medium, design: .monospaced))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.78)
                .foregroundStyle(isCopied ? DS.Colors.statusNormal : (canCopy ? .primary : .secondary))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .dsPointingHand(canCopy)
    }

    private func copyToClipboard(_ value: String, tag: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
        copiedTag = tag
        copyResetTask?.cancel()
        copyResetTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_100_000_000)
            guard !Task.isCancelled else { return }
            copiedTag = nil
        }
    }
}

// MARK: - iStat 风格侧边多时段网络频谱浮层（5m / 10m / 1h / 7h / 1天）

private struct PopoverRateHistoryFlyoutView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var live: LiveRateState
    @Environment(\.dsBandwidthUnit) private var envUnit
    @Environment(\.dsPalette) private var envPalette

    @AppStorage("popoverRateFlyoutWindow") private var selectedWindowRaw: String = OverviewTrendWindow.h1.rawValue
    @State private var historicalPoints: [OverviewTrendPoint] = []
    @State private var isLoading: Bool = false
    @State private var hoveredHistoricalIdx: Int? = nil
    @State private var showWindowPicker: Bool = false

    private static let supportedWindows: [OverviewTrendWindow] = OverviewTrendWindow.allCases

    private var selectedWindow: OverviewTrendWindow {
        OverviewTrendWindow(rawValue: selectedWindowRaw) ?? .h1
    }

    private func windowDisplayName(_ w: OverviewTrendWindow) -> String {
        switch w {
        case .m1: return "1 分钟"
        case .m5: return "5 分钟"
        case .m10: return "10 分钟"
        case .h1: return "1 小时"
        case .h7: return "7 小时"
        case .d1: return "1 天"
        case .d7: return "7 天"
        case .d14: return "14 天"
        case .d30: return "30 天"
        }
    }

    private var scope: RateScopeMode {
        appState.settings.rateScope
    }

    private var liveWindowPoints: [RatePoint] {
        let cutoff = Date().addingTimeInterval(TimeInterval(-selectedWindow.liveMinutes * 60 - 15))
        let sliced = Fmt.sliceRateHistory(live.rateHistory, since: cutoff)
        return sliced.isEmpty ? live.rateHistory : sliced
    }

    private var livePeakRates: (up: Double, down: Double) {
        let slots = DSCenteredMirroredRateChart.buildSlots(
            points: liveWindowPoints,
            windowSeconds: TimeInterval(selectedWindow.liveMinutes * 60),
            scope: scope,
            slotCount: 60
        )
        return (slots.map(\.upRate).max() ?? 0, slots.map(\.downRate).max() ?? 0)
    }

    private var historicalRateSeries: [(upRate: Double, downRate: Double, label: String)] {
        let sec = Double(max(1, selectedWindow.bucketSeconds))
        return historicalPoints.map { pt in
            let uBytes: UInt64 = scope == .wanOnly
                ? pt.bucket.wanUp
                : max(pt.bucket.totalUp, pt.bucket.wanUp &+ pt.bucket.lanUp)
            let dBytes: UInt64 = scope == .wanOnly
                ? pt.bucket.wanDown
                : max(pt.bucket.totalDown, pt.bucket.wanDown &+ pt.bucket.lanDown)
            return (Double(uBytes) / sec, Double(dBytes) / sec, pt.label)
        }
    }

    private var historicalTotals: (upPeakRate: Double, downPeakRate: Double, upBytes: UInt64, downBytes: UInt64) {
        let series = historicalRateSeries
        let maxU = series.map(\.upRate).max() ?? 0
        let maxD = series.map(\.downRate).max() ?? 0
        var sumU: UInt64 = 0
        var sumD: UInt64 = 0
        for pt in historicalPoints {
            if scope == .wanOnly {
                sumU &+= pt.bucket.wanUp
                sumD &+= pt.bucket.wanDown
            } else {
                sumU &+= max(pt.bucket.totalUp, pt.bucket.wanUp &+ pt.bucket.lanUp)
                sumD &+= max(pt.bucket.totalDown, pt.bucket.wanDown &+ pt.bucket.lanDown)
            }
        }
        return (maxU, maxD, sumU, sumD)
    }

    var body: some View {
        let _ = envPalette
        ZStack(alignment: .topTrailing) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Text("网络")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(DS.Glass.Accent.blue)

                    Spacer()

                    Button {
                        withAnimation(DS.Motion.disclosure) {
                            showWindowPicker.toggle()
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text(verbatim: windowDisplayName(selectedWindow))
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(DS.Glass.Ink.primary)
                                .monospacedDigit()
                            Image(systemName: "chevron.down")
                                .font(.system(size: 8, weight: .bold))
                                .foregroundStyle(DS.Glass.Ink.secondary)
                                .rotationEffect(.degrees(showWindowPicker ? 180 : 0))
                        }
                        .padding(.horizontal, 9)
                        .frame(height: 22)
                        .liquidGlassControl(
                            in: Capsule(style: .continuous),
                            tint: showWindowPicker ? DS.Glass.Accent.blue : .white,
                            tintOpacity: showWindowPicker ? 0.24 : 0.09,
                            isHovered: showWindowPicker
                        )
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                    .dsPointingHand()
                }

                if selectedWindow.isLiveRateWindow {
                    DSCenteredMirroredRateChart(
                        points: liveWindowPoints,
                        windowSeconds: TimeInterval(selectedWindow.liveMinutes * 60),
                        scope: scope,
                        slotCount: 72,
                        axisSide: .none,
                        showBottomTimeAxis: false
                    )
                    .frame(height: 172)

                    let peaks = livePeakRates
                    footerRow(
                        upLabel: Fmt.menuRate(peaks.up, unit: envUnit),
                        downLabel: Fmt.menuRate(peaks.down, unit: envUnit),
                        prefix: "峰值"
                    )
                } else {
                    let series = historicalRateSeries
                    if isLoading && series.isEmpty {
                        ProgressView()
                            .frame(maxWidth: .infinity)
                            .frame(height: 172)
                    } else {
                        historicalMirroredSpectrum(series: series)
                            .frame(height: 172)
                    }

                    let tot = historicalTotals
                    footerRow(
                        upLabel: "\(Fmt.menuRate(tot.upPeakRate, unit: envUnit)) · \(Fmt.bytes(tot.upBytes))",
                        downLabel: "\(Fmt.menuRate(tot.downPeakRate, unit: envUnit)) · \(Fmt.bytes(tot.downBytes))",
                        prefix: ""
                    )
                }
            }

            // 同源暗色微极光玻璃自定义时间范围弹出面板（替代风格割裂的系统原生 Menu）
            if showWindowPicker {
                Color.black.opacity(0.001)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        withAnimation(DS.Motion.disclosure) {
                            showWindowPicker = false
                        }
                    }

                let gridCols = [
                    GridItem(.fixed(58), spacing: 4),
                    GridItem(.fixed(58), spacing: 4),
                    GridItem(.fixed(58), spacing: 4),
                ]
                let pickerShape = RoundedRectangle(cornerRadius: DS.Glass.Radius.lg, style: .continuous)

                LazyVGrid(columns: gridCols, spacing: 4) {
                    ForEach(Self.supportedWindows) { w in
                        let isSelected = (w == selectedWindow)
                        Button {
                            withAnimation(DS.Motion.disclosure) {
                                selectedWindowRaw = w.rawValue
                                showWindowPicker = false
                            }
                        } label: {
                            Text(verbatim: windowDisplayName(w))
                                .font(.system(size: 10.5, weight: isSelected ? .semibold : .medium))
                                .monospacedDigit()
                                .foregroundStyle(isSelected ? DS.Glass.Ink.primary : DS.Glass.Ink.secondary)
                                .frame(maxWidth: .infinity)
                                .frame(height: 24)
                                .background(
                                    RoundedRectangle(cornerRadius: DS.Glass.Radius.xs, style: .continuous)
                                        .fill(isSelected ? DS.Glass.Accent.blue.opacity(0.28) : Color.white.opacity(0.05))
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: DS.Glass.Radius.xs, style: .continuous)
                                        .strokeBorder(
                                            isSelected ? DS.Glass.Accent.blue.opacity(0.65) : Color.white.opacity(0.07),
                                            lineWidth: 0.5
                                        )
                                )
                        }
                        .buttonStyle(.plain)
                        .dsPointingHand()
                    }
                }
                .frame(width: 182)
                .padding(7)
                .background(
                    ZStack {
                        pickerShape.fill(Color(red: 0.06, green: 0.08, blue: 0.14, opacity: 0.94))
                        LiquidGlassAuroraBackdrop(intensity: 0.7)
                            .clipShape(pickerShape)
                    }
                )
                .overlay(
                    pickerShape.strokeBorder(
                        DS.Glass.Border.windowTopLitGradient(highContrast: false),
                        lineWidth: 0.75
                    )
                )
                .shadow(color: Color.black.opacity(0.45), radius: 14, x: 0, y: 6)
                .padding(.top, 26)
                .transition(.opacity.combined(with: .scale(scale: 0.94, anchor: .topTrailing)))
                .zIndex(50)
            }
        }
        .onAppear { reloadIfNeeded() }
        .onChange(of: selectedWindowRaw) { _, _ in reloadIfNeeded() }
        .onChange(of: appState.dbFlushGeneration) { _, _ in reloadIfNeeded() }
    }

    private func historicalMirroredSpectrum(series: [(upRate: Double, downRate: Double, label: String)]) -> some View {
        let peakUp = series.map(\.upRate).max() ?? 0
        let peakDown = series.map(\.downRate).max() ?? 0
        let scaleUp = max(1024.0, peakUp * 1.12)
        let scaleDown = max(1024.0, peakDown * 1.12)

        return GeometryReader { geo in
            let plotH = max(28, geo.size.height)
            let plotW = max(60, geo.size.width)
            let plotRect = CGRect(x: 0, y: 0, width: plotW, height: plotH)
            let midY = plotH * 0.5
            let halfH = max(6, (plotH - 4) * 0.5)
            let count = max(1, series.count)
            let gap: CGFloat = max(1.0, min(2.0, plotW * 0.0045))
            let barW = max(1.6, (plotW - gap * CGFloat(count - 1)) / CGFloat(count))
            let corner = min(1.8, barW * 0.48)

            ZStack(alignment: .topLeading) {
                Canvas { ctx, _ in
                    var zeroAxis = Path()
                    zeroAxis.move(to: CGPoint(x: 0, y: midY))
                    zeroAxis.addLine(to: CGPoint(x: plotW, y: midY))
                    ctx.stroke(zeroAxis, with: .color(Color.primary.opacity(0.16)), lineWidth: 0.8)

                    let upShading = GraphicsContext.Shading.linearGradient(
                        Gradient(colors: [DS.Colors.uploadBright, DS.Colors.uploadDeep]),
                        startPoint: CGPoint(x: 0, y: 0),
                        endPoint: CGPoint(x: 0, y: midY)
                    )
                    let downShading = GraphicsContext.Shading.linearGradient(
                        Gradient(colors: [DS.Colors.downloadDeep, DS.Colors.downloadBright]),
                        startPoint: CGPoint(x: 0, y: midY),
                        endPoint: CGPoint(x: 0, y: plotH)
                    )

                    for (idx, item) in series.enumerated() {
                        let bx = CGFloat(idx) * (barW + gap)
                        if item.upRate > 0.5 {
                            let ratio = min(1.0, item.upRate / scaleUp)
                            let h = max(1.3, CGFloat(pow(ratio, 0.78)) * halfH)
                            let r = CGRect(x: bx, y: midY - 0.6 - h, width: barW, height: h)
                            ctx.fill(Path(roundedRect: r, cornerRadius: corner), with: upShading)
                        }
                        if item.downRate > 0.5 {
                            let ratio = min(1.0, item.downRate / scaleDown)
                            let h = max(1.3, CGFloat(pow(ratio, 0.78)) * halfH)
                            let r = CGRect(x: bx, y: midY + 0.6, width: barW, height: h)
                            ctx.fill(Path(roundedRect: r, cornerRadius: corner), with: downShading)
                        }
                    }
                }
                .allowsHitTesting(false)

                Rectangle()
                    .fill(Color.clear)
                    .frame(width: plotW, height: plotH)
                    .contentShape(Rectangle())
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let loc):
                            guard !series.isEmpty else { return }
                            let ratio = min(0.999, max(0.0, loc.x / max(1, plotW)))
                            let newIdx = min(series.count - 1, max(0, Int(ratio * Double(series.count))))
                            if hoveredHistoricalIdx != newIdx {
                                hoveredHistoricalIdx = newIdx
                            }
                        case .ended:
                            if hoveredHistoricalIdx != nil {
                                hoveredHistoricalIdx = nil
                            }
                        }
                    }

                if let hi = hoveredHistoricalIdx, hi >= 0, hi < series.count, hi < historicalPoints.count {
                    let anchorX = CGFloat(hi) * (barW + gap) + barW / 2.0
                    let item = series[hi]
                    let tipTitle = historicalPoints[hi].tooltipTitle
                    DSPlotFloatingTooltip(
                        plotRect: plotRect,
                        anchorX: anchorX,
                        chipWidth: DSChartTooltipChip.Style.regular.totalWidth,
                        chipHeight: DSChartTooltipChip.Style.regular.height
                    ) {
                        DSChartTooltipChip(
                            title: tipTitle,
                            uploadText: Fmt.menuRate(item.upRate, unit: envUnit),
                            downloadText: Fmt.menuRate(item.downRate, unit: envUnit),
                            style: .regular
                        )
                    }
                }
            }
        }
    }

    private func footerRow(upLabel: String, downLabel: String, prefix: String) -> some View {
        HStack(spacing: 8) {
            HStack(spacing: 4) {
                Circle().fill(DS.Colors.upload).frame(width: 6.5, height: 6.5)
                Text(verbatim: "\(prefix.isEmpty ? "" : "\(prefix)")上传")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
                Text(verbatim: upLabel)
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .monospacedDigit()
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            HStack(spacing: 4) {
                Circle().fill(DS.Colors.download).frame(width: 6.5, height: 6.5)
                Text(verbatim: "\(prefix.isEmpty ? "" : "\(prefix)")下载")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
                Text(verbatim: downLabel)
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .monospacedDigit()
                    .lineLimit(1)
            }
        }
    }

    private func reloadIfNeeded() {
        let win = selectedWindow
        guard !win.isLiveRateWindow else { return }
        isLoading = true
        appState.db.queryOverviewTrendSeriesAsync(
            window: win,
            locationFilter: appState.locationFilter
        ) { pts in
            historicalPoints = pts
            isLoading = false
        }
    }
}
