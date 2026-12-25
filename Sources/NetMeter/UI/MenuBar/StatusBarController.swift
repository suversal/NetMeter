import AppKit
import SwiftUI

/// 驱动主浮窗 SwiftUI 层的入场/退场微缩放与位移动效（严格遵循减弱动态效果）
@MainActor
private final class MenuBarPanelMotionState: ObservableObject {
    @Published var isPresented: Bool = false
}

/// 透明无边框悬浮面板（遵循 Duoasa/Liquid-Glass-Design-Spec §6.1）：
/// - `isOpaque = false` + `backgroundColor = .clear` + `hasShadow = false`，不铺系统磨砂底，让液态玻璃直接折射桌面背景
/// - 覆盖 `canBecomeKey` / `canBecomeMain` 返回 `true`（不使用 `.nonactivatingPanel`），支持点击聚焦与 Esc 快捷键收起
private final class LiquidGlassMenuPanel: NSPanel {
    var onCancelRequested: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    override func cancelOperation(_ sender: Any?) {
        onCancelRequested?()
    }
}

private struct MenuBarPanelMotionContainer<Content: View>: View {
    @ObservedObject var motion: MenuBarPanelMotionState
    let content: Content

    var body: some View {
        let reduce = DS.Motion.shouldReduceMotion
        content
            .scaleEffect(
                (motion.isPresented || reduce) ? 1.0 : 0.968,
                anchor: .top
            )
            .offset(y: (motion.isPresented || reduce) ? 0 : -6)
            .animation(
                motion.isPresented ? DS.Motion.glassPopIn : (reduce ? nil : .easeIn(duration: 0.14)),
                value: motion.isPresented
            )
    }
}

@MainActor
final class StatusBarController: NSObject {
    private let appState: AppState
    private let statusItem: NSStatusItem
    private var menuPanel: LiquidGlassMenuPanel?
    private var hostingController: NSHostingController<AnyView>?
    private let panelMotion = MenuBarPanelMotionState()
    private var visibilityToken: Int = 0
    private var globalClickMonitor: Any?
    private var localClickMonitor: Any?
    private var appResignObserver: NSObjectProtocol?
    private var previousFrontmostApp: NSRunningApplication?
    private var isPanelShown: Bool = false
    private let hoverCoordinator = InterfaceHoverCoordinator()
    private lazy var detailPanelController = InterfaceDetailPanelController(
        appState: appState,
        coordinator: hoverCoordinator
    )

    private var lastCacheKey: String = ""
    private var lastObservedIsDarkMenu: Bool? = nil
    private var appearanceObservation: NSKeyValueObservation?
    private let menuRateFont = NSFont.monospacedDigitSystemFont(ofSize: 9.0, weight: .medium)
    private let menuArrowFont = NSFont.systemFont(ofSize: 8.5, weight: .semibold)
    private lazy var cachedDualArrowWidth: CGFloat = ("↑" as NSString).size(withAttributes: [.font: menuArrowFont]).width
    private let singleRateFont = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .medium)
    private let singleArrowFont = NSFont.systemFont(ofSize: 10, weight: .semibold)
    private lazy var cachedSingleArrowWidth: CGFloat = ("↑" as NSString).size(withAttributes: [.font: singleArrowFont]).width
    private let rightParagraphStyle: NSParagraphStyle = {
        let style = NSMutableParagraphStyle()
        style.alignment = .right
        style.lineBreakMode = .byClipping
        return style
    }()

    init(appState: AppState) {
        self.appState = appState
        self.statusItem = NSStatusBar.system.statusItem(withLength: 58)
        super.init()

        configureStatusButton()

        // 严防 KVO 死循环：macOS 状态栏设置 button.image 会触发 _viewDidChangeAppearance 重新派发 effectiveAppearance；
        // 仅当深浅色模式真正发生翻转时才刷新，绝不清空 lastCacheKey 自激重绘！
        appearanceObservation = statusItem.button?.observe(\.effectiveAppearance, options: [.new]) { [weak self] button, _ in
            let isDark = button.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            Task { @MainActor [weak self] in
                guard let self, self.lastObservedIsDarkMenu != isDark else { return }
                self.lastObservedIsDarkMenu = isDark
                self.refreshStatusBarAppearance()
            }
        }

        hoverCoordinator.onFlyoutStateChanged = { [weak self] in
            guard let self else { return }
            self.detailPanelController.syncWithCoordinator(popoverViewController: self.hostingController)
        }
        hoverCoordinator.onDismissPopoverRequested = { [weak self] in
            self?.closePopover()
        }

        appState.onMenuBarNeedsRefresh = { [weak self] in
            self?.refreshStatusBarAppearance()
        }
        appState.onPopoverSizeNeedsRefresh = { [weak self] in
            self?.refreshOpenPopoverSize()
        }
        refreshStatusBarAppearance()
    }

    deinit {
        if let m = globalClickMonitor { NSEvent.removeMonitor(m) }
        if let m = localClickMonitor { NSEvent.removeMonitor(m) }
        if let obs = appResignObserver { NotificationCenter.default.removeObserver(obs) }
    }

    private func ensurePanelLoaded() -> LiquidGlassMenuPanel {
        if let existing = menuPanel {
            return existing
        }

        let rootView = AnyView(
            MenuBarPanelMotionContainer(
                motion: panelMotion,
                content: PopoverView(
                    appState: appState,
                    hoverCoordinator: hoverCoordinator,
                    onDismissPopover: { [weak self] in self?.closePopover() }
                )
            )
            .environment(\.colorScheme, .dark)
            .environment(\.liquidGlassColorScheme, .dark)
            .environment(\.liquidGlassEnabled, true)
            .environment(\.liquidGlassActive, true)
        )
        let hosting = NSHostingController(rootView: rootView)
        hosting.sizingOptions = [.preferredContentSize]
        hosting.view.wantsLayer = true
        hosting.view.layer?.backgroundColor = NSColor.clear.cgColor

        let panel = LiquidGlassMenuPanel(
            contentRect: NSRect(x: 0, y: 0, width: 376, height: 640),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .popUpMenu
        panel.hidesOnDeactivate = false
        panel.isMovable = false
        panel.collectionBehavior = [.transient, .ignoresCycle, .moveToActiveSpace]
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.contentViewController = hosting
        panel.onCancelRequested = { [weak self] in
            self?.closePopover()
        }

        self.hostingController = hosting
        self.menuPanel = panel
        return panel
    }

    private func positionPanel(_ panel: NSPanel, anchorTop: Bool, animated: Bool = false) {
        guard let hosting = hostingController else { return }
        hosting.view.invalidateIntrinsicContentSize()
        hosting.view.layoutSubtreeIfNeeded()
        let fit = hosting.view.fittingSize
        let targetW = max(360, ceil(fit.width))
        let targetH = max(240, ceil(fit.height))

        let screen = statusItem.button?.window?.screen ?? NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let clampedH = min(targetH, max(240, visible.height - 16))

        let targetOriginX: CGFloat
        let targetTopY: CGFloat

        if anchorTop, panel.isVisible {
            targetTopY = panel.frame.maxY
            targetOriginX = panel.frame.minX
        } else if let button = statusItem.button, let buttonWindow = button.window {
            let rectInWin = button.convert(button.bounds, to: nil)
            let buttonScreenRect = buttonWindow.convertToScreen(rectInWin)
            targetTopY = min(visible.maxY - 4, buttonScreenRect.minY - 6)
            targetOriginX = round(buttonScreenRect.midX - targetW / 2.0)
        } else {
            targetTopY = visible.maxY - 6
            targetOriginX = round(visible.maxX - targetW - 12)
        }

        let clampedX = min(max(visible.minX + 8, targetOriginX), visible.maxX - targetW - 8)
        let clampedY = max(visible.minY + 8, targetTopY - clampedH)
        let frame = NSRect(x: clampedX, y: clampedY, width: targetW, height: clampedH)
        guard panel.frame != frame else { return }

        if animated && !DS.Motion.shouldReduceMotion && panel.isVisible {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.22
                ctx.timingFunction = DS.Motion.smoothEaseOutTimingFunction
                panel.animator().setFrame(frame, display: true)
            }
        } else {
            panel.setFrame(frame, display: true)
        }
    }

    private func installDismissMonitors() {
        removeDismissMonitors()

        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isPanelShown else { return }
                let loc = NSEvent.mouseLocation
                if self.isPointInsidePanelOrFlyout(loc) || self.isPointInsideStatusButton(loc) {
                    return
                }
                self.closePopover()
            }
        }

        localClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard let self, self.isPanelShown else { return event }
            let loc = NSEvent.mouseLocation
            if self.isPointInsidePanelOrFlyout(loc) || self.isPointInsideStatusButton(loc) {
                return event
            }
            // 允许弹窗内部 SwiftUI Menu 弹出菜单正常点击
            if let win = event.window, win.level.rawValue >= NSWindow.Level.popUpMenu.rawValue {
                return event
            }
            self.closePopover()
            return event
        }

        appResignObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isPanelShown else { return }
                self.closePopover()
            }
        }
    }

    private func removeDismissMonitors() {
        if let m = globalClickMonitor {
            NSEvent.removeMonitor(m)
            globalClickMonitor = nil
        }
        if let m = localClickMonitor {
            NSEvent.removeMonitor(m)
            localClickMonitor = nil
        }
        if let obs = appResignObserver {
            NotificationCenter.default.removeObserver(obs)
            appResignObserver = nil
        }
    }

    private func isPointInsidePanelOrFlyout(_ screenPoint: NSPoint) -> Bool {
        if let frame = menuPanel?.frame, frame.contains(screenPoint) {
            return true
        }
        if let flyout = detailPanelController.currentPanelFrame, flyout.contains(screenPoint) {
            return true
        }
        return false
    }

    private func isPointInsideStatusButton(_ screenPoint: NSPoint) -> Bool {
        guard let button = statusItem.button, let win = button.window else { return false }
        let rectInWin = button.convert(button.bounds, to: nil)
        return win.convertToScreen(rectInWin).contains(screenPoint)
    }

    private func refreshOpenPopoverSize() {
        guard isPanelShown, menuPanel != nil else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isPanelShown, let panel = self.menuPanel else { return }
            self.positionPanel(panel, anchorTop: true, animated: true)
            self.detailPanelController.repositionIfVisible()
        }
    }

    private func configureStatusButton() {
        guard let button = statusItem.button else { return }
        button.target = self
        button.action = #selector(handleStatusBarClick(_:))
        button.sendAction(on: [.leftMouseDown, .rightMouseUp])
        button.imagePosition = .imageOnly
        button.toolTip = "NetMeter — 左键查看实时网速与流量统计，右键打开快捷菜单"
        button.setAccessibilityLabel("NetMeter 网络流量监控")
    }

    @objc private func handleStatusBarClick(_ sender: AnyObject?) {
        let ev = NSApp.currentEvent
        let isRightClick = (ev?.type == .rightMouseUp)
            || (ev?.type == .leftMouseDown && ev?.modifierFlags.contains(.control) == true)
        if isRightClick {
            closePopover()
            presentContextMenu()
        } else {
            togglePopover()
        }
    }

    private func presentContextMenu() {
        guard let button = statusItem.button else { return }
        let menu = NSMenu(title: "NetMeter")

        let openOverview = NSMenuItem(title: "打开主窗口概览", action: #selector(menuOpenOverview), keyEquivalent: "")
        openOverview.target = self
        menu.addItem(openOverview)

        let openAIGuard = NSMenuItem(title: "打开 AI 护航中心…", action: #selector(menuOpenAIGuard), keyEquivalent: "")
        openAIGuard.target = self
        menu.addItem(openAIGuard)

        let openReport = NSMenuItem(title: "生成 A4 流量报告…", action: #selector(menuOpenReport), keyEquivalent: "")
        openReport.target = self
        menu.addItem(openReport)

        menu.addItem(.separator())

        let wanScopeItem = NSMenuItem(title: "速率口径：仅公网流量（推荐）", action: #selector(menuSelectWanScope), keyEquivalent: "")
        wanScopeItem.target = self
        wanScopeItem.state = appState.settings.rateScope == .wanOnly ? .on : .off
        menu.addItem(wanScopeItem)

        let totalScopeItem = NSMenuItem(title: "速率口径：全部流量（含局域网）", action: #selector(menuSelectTotalScope), keyEquivalent: "")
        totalScopeItem.target = self
        totalScopeItem.state = appState.settings.rateScope == .totalInterface ? .on : .off
        menu.addItem(totalScopeItem)

        let maskIPItem = NSMenuItem(title: "公网与内网 IP 隐私打码", action: #selector(menuToggleMaskIP), keyEquivalent: "")
        maskIPItem.target = self
        maskIPItem.state = appState.settings.maskPublicIPs ? .on : .off
        menu.addItem(maskIPItem)

        menu.addItem(.separator())

        let openSettings = NSMenuItem(title: "设置…", action: #selector(menuOpenSettings), keyEquivalent: ",")
        openSettings.target = self
        menu.addItem(openSettings)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "退出 NetMeter", action: #selector(menuQuitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu
        button.performClick(nil)
        statusItem.menu = nil
    }

    @objc private func menuOpenOverview() {
        appState.openDashboard(section: .overview)
    }

    @objc private func menuOpenAIGuard() {
        appState.openDashboard(section: .aiGuard)
    }

    @objc private func menuOpenReport() {
        appState.openDashboard(section: .report)
    }

    @objc private func menuSelectWanScope() {
        appState.settings.rateScope = .wanOnly
    }

    @objc private func menuSelectTotalScope() {
        appState.settings.rateScope = .totalInterface
    }

    @objc private func menuToggleMaskIP() {
        appState.settings.maskPublicIPs.toggle()
    }

    @objc private func menuOpenSettings() {
        appState.openDashboard(section: .settings)
    }

    @objc private func menuQuitApp() {
        NSApplication.shared.terminate(nil)
    }

    func togglePopover() {
        if isPanelShown {
            closePopover()
        } else {
            showPopover()
        }
    }

    func showPopover() {
        let panel = ensurePanelLoaded()
        visibilityToken &+= 1
        appState.isPopoverVisible = true
        appState.applyLatestSnapshotToPublishedUI()
        isPanelShown = true
        statusItem.button?.highlight(true)

        positionPanel(panel, anchorTop: false, animated: false)
        installDismissMonitors()

        if DS.Motion.shouldReduceMotion {
            panelMotion.isPresented = true
            panel.alphaValue = 1
            panel.makeKeyAndOrderFront(nil)
        } else {
            panelMotion.isPresented = false
            panel.alphaValue = 0
            panel.makeKeyAndOrderFront(nil)
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.22
                ctx.timingFunction = DS.Motion.smoothEaseOutTimingFunction
                panel.animator().alphaValue = 1
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isPanelShown else { return }
                self.panelMotion.isPresented = true
            }
        }
        if let front = NSWorkspace.shared.frontmostApplication,
           front.processIdentifier != NSRunningApplication.current.processIdentifier {
            previousFrontmostApp = front
        }
        NSApp.activate(ignoringOtherApps: true)

        DispatchQueue.main.async { [weak self] in
            guard let self, self.isPanelShown, let panel = self.menuPanel else { return }
            self.positionPanel(panel, anchorTop: false, animated: false)
        }
    }

    func closePopover() {
        visibilityToken &+= 1
        let token = visibilityToken
        hoverCoordinator.dismissImmediately()
        detailPanelController.hide(animated: false)
        removeDismissMonitors()
        statusItem.button?.highlight(false)
        isPanelShown = false
        appState.isPopoverVisible = false

        let restoreTarget = previousFrontmostApp
        previousFrontmostApp = nil
        if NSApp.isActive, !appState.isDashboardVisible, let prev = restoreTarget, !prev.isTerminated {
            prev.activate(options: [])
        }

        guard let panel = menuPanel, panel.isVisible else {
            panelMotion.isPresented = false
            return
        }

        if DS.Motion.shouldReduceMotion {
            panelMotion.isPresented = false
            panel.orderOut(nil)
        } else {
            panelMotion.isPresented = false
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.14
                ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
                panel.animator().alphaValue = 0
            }, completionHandler: { [weak self, weak panel] in
                Task { @MainActor [weak self, weak panel] in
                    guard let self, self.visibilityToken == token, !self.isPanelShown else { return }
                    panel?.orderOut(nil)
                }
            })
        }
    }

    func refreshStatusBarAppearance() {
        guard let button = statusItem.button else { return }
        let mode = appState.settings.menuBarMode

        // 判断公网上传是否超过告警阈值（超限时菜单栏数字变橙红色）
        let wanMbps = appState.menuWanUpRate * 8.0 / 1_000_000.0
        let overThreshold = appState.settings.alertsEnabled
            && appState.settings.uploadAlertThresholdMbps > 0
            && wanMbps >= appState.settings.uploadAlertThresholdMbps
        let isAlert = appState.isUploadAlertActive || overThreshold

        let isDarkMenu = button.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        lastObservedIsDarkMenu = isDarkMenu
        let extraBitsW: CGFloat = appState.settings.bandwidthUnit == .bitsPerSec ? 6 : 0

        switch mode {
        case .iconOnly:
            let key = "icon|\(isAlert)|\(isDarkMenu)"
            guard key != lastCacheKey else { return }
            lastCacheKey = key
            if statusItem.length != NSStatusItem.squareLength {
                statusItem.length = NSStatusItem.squareLength
            }
            let symConfig = NSImage.SymbolConfiguration(pointSize: 14, weight: .medium)
            if var sym = NSImage(systemSymbolName: "arrow.up.arrow.down.circle", accessibilityDescription: "NetMeter")?
                .withSymbolConfiguration(symConfig) {
                if isAlert {
                    let tinted = NSImage(size: sym.size, flipped: false) { rect in
                        sym.draw(in: rect)
                        DS.NSColors.statusAnomaly.set()
                        rect.fill(using: .sourceAtop)
                        return true
                    }
                    tinted.isTemplate = false
                    sym = tinted
                } else {
                    sym.isTemplate = true
                }
                button.image = sym
            }

        case .wanUploadOnly:
            let upStr = Fmt.menuRate(appState.menuWanUpRate)
            let key = "wan|\(upStr)|\(isAlert)|\(isDarkMenu)|\(extraBitsW)"
            guard key != lastCacheKey else { return }
            lastCacheKey = key
            let width: CGFloat = 58 + extraBitsW
            if abs(statusItem.length - width) > 0.1 {
                statusItem.length = width
            }
            button.image = renderSingleLineImage(text: upStr, width: width - 4, isAlert: isAlert)

        case .dualLine:
            let upStr = Fmt.menuRate(appState.menuUpRate)
            let downStr = Fmt.menuRate(appState.menuDownRate)
            let key = "dual|\(upStr)|\(downStr)|\(isAlert)|\(isDarkMenu)|\(extraBitsW)"
            guard key != lastCacheKey else { return }
            lastCacheKey = key
            let width: CGFloat = 58 + extraBitsW
            if abs(statusItem.length - width) > 0.1 {
                statusItem.length = width
            }
            button.image = renderDualLineImage(upText: upStr, downText: downStr, width: width - 4, isAlert: isAlert, isDarkMenu: isDarkMenu)

        case .graphAndDualLine:
            let upStr = Fmt.menuRate(appState.menuUpRate)
            let downStr = Fmt.menuRate(appState.menuDownRate)
            let bars = buildMiniSpectrumBars(count: MenuBarDisplayMode.spectrumBarCount)
            let barSig = bars.map { "\(Int($0.upNorm * 15)):\(Int($0.downNorm * 15))" }.joined(separator: ",")
            let key = "gdual|\(upStr)|\(downStr)|\(isAlert)|\(isDarkMenu)|\(extraBitsW)|\(appState.settings.accentPalette.rawValue)|\(barSig)"
            guard key != lastCacheKey else { return }
            lastCacheKey = key
            let width: CGFloat = 94 + extraBitsW
            if abs(statusItem.length - width) > 0.1 {
                statusItem.length = width
            }
            button.image = renderGraphAndDualLineImage(
                bars: bars,
                upText: upStr,
                downText: downStr,
                width: width - 4,
                isAlert: isAlert,
                isDarkMenu: isDarkMenu
            )
        }
    }

    private func buildMiniSpectrumBars(count: Int) -> [(upNorm: CGFloat, downNorm: CGFloat)] {
        let sourceHistory: [RatePoint] = {
            if !appState.menuRateHistory.isEmpty { return appState.menuRateHistory }
            if !appState.rateHistory.isEmpty { return appState.rateHistory }
            return appState.latestRateHistoryFallback
        }()
        let recent = sourceHistory.suffix(count)
        let padCount = max(0, count - recent.count)
        let useWan = appState.settings.rateScope == .wanOnly

        var maxU = 1024.0
        var maxD = 1024.0
        var raw = [(u: Double, d: Double)]()
        raw.reserveCapacity(count)
        for _ in 0..<padCount {
            raw.append((0, 0))
        }
        for pt in recent {
            let u = max(0, useWan ? pt.wanUpRate : pt.totalUpRate)
            let d = max(0, useWan ? pt.wanDownRate : pt.totalDownRate)
            if u * 1.1 > maxU { maxU = u * 1.1 }
            if d * 1.1 > maxD { maxD = d * 1.1 }
            raw.append((u, d))
        }

        var out: [(upNorm: CGFloat, downNorm: CGFloat)] = []
        out.reserveCapacity(raw.count)
        for item in raw {
            let un: CGFloat = item.u > 1 ? CGFloat(pow(min(1.0, item.u / maxU), 0.76)) : 0
            let dn: CGFloat = item.d > 1 ? CGFloat(pow(min(1.0, item.d / maxD), 0.76)) : 0
            out.append((un, dn))
        }
        return out
    }

    private func renderGraphAndDualLineImage(
        bars: [(upNorm: CGFloat, downNorm: CGFloat)],
        upText: String,
        downText: String,
        width: CGFloat,
        isAlert: Bool,
        isDarkMenu: Bool
    ) -> NSImage {
        let size = NSSize(width: width, height: 22)
        let img = NSImage(size: size, flipped: true) { [menuRateFont, menuArrowFont, cachedDualArrowWidth, rightParagraphStyle] rect in
            let normalTextFg = isDarkMenu ? NSColor.white : NSColor.black
            let upTextFg = isAlert ? DS.NSColors.statusAnomaly : normalTextFg
            let downTextFg = normalTextFg
            let axisColor = (isDarkMenu ? NSColor.white : NSColor.black).withAlphaComponent(0.24)
            let upBarColor = isAlert ? DS.NSColors.statusAnomaly : DS.NSColors.upload
            let downBarColor = DS.NSColors.download

            // 左侧 22×16pt 微缩镜像频谱图
            let graphX: CGFloat = 1.0
            let graphW: CGFloat = 22.0
            let midY: CGFloat = 11.0
            let halfH: CGFloat = 7.5

            axisColor.setFill()
            NSBezierPath(rect: NSRect(x: graphX, y: midY - 0.3, width: graphW, height: 0.6)).fill()

            let count = max(1, bars.count)
            let gap: CGFloat = 0.65
            let barW = max(1.2, (graphW - gap * CGFloat(count - 1)) / CGFloat(count))

            for (idx, b) in bars.enumerated() {
                let bx = graphX + CGFloat(idx) * (barW + gap)
                if b.upNorm > 0.01 {
                    let h = max(1.2, b.upNorm * halfH)
                    upBarColor.setFill()
                    NSBezierPath(roundedRect: NSRect(x: bx, y: midY - 0.5 - h, width: barW, height: h), xRadius: 0.6, yRadius: 0.6).fill()
                }
                if b.downNorm > 0.01 {
                    let h = max(1.2, b.downNorm * halfH)
                    downBarColor.setFill()
                    NSBezierPath(roundedRect: NSRect(x: bx, y: midY + 0.5, width: barW, height: h), xRadius: 0.6, yRadius: 0.6).fill()
                }
            }

            // 右侧固定宽度双行等宽数字（复用预缓存字体与段落样式，零重复描述符分配）
            let font = menuRateFont
            let arrowFont = menuArrowFont
            let rightStyle = rightParagraphStyle

            let upNumAttrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: upTextFg,
                .paragraphStyle: rightStyle,
            ]
            let upArrowAttrs: [NSAttributedString.Key: Any] = [
                .font: arrowFont,
                .foregroundColor: upTextFg,
            ]
            let downNumAttrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: downTextFg,
                .paragraphStyle: rightStyle,
            ]
            let downArrowAttrs: [NSAttributedString.Key: Any] = [
                .font: arrowFont,
                .foregroundColor: downTextFg,
            ]

            let textOriginX: CGFloat = 25.5
            let arrowWidth = cachedDualArrowWidth
            let upW = (upText as NSString).size(withAttributes: [.font: font]).width
            let downW = (downText as NSString).size(withAttributes: [.font: font]).width
            let arrowGap: CGFloat = 1.5
            let maxTextW = min(rect.width - textOriginX - arrowWidth - arrowGap - 1, max(upW, downW))
            let arrowX = max(textOriginX, rect.width - 1 - maxTextW - arrowGap - arrowWidth)
            let textX = arrowX + arrowWidth + arrowGap
            let textW = max(1, rect.width - 1 - textX)

            ("↑" as NSString).draw(in: NSRect(x: arrowX, y: 0.5, width: arrowWidth + 1, height: 10.5), withAttributes: upArrowAttrs)
            (upText as NSString).draw(in: NSRect(x: textX, y: 0.5, width: textW, height: 10.5), withAttributes: upNumAttrs)

            ("↓" as NSString).draw(in: NSRect(x: arrowX, y: 11.0, width: arrowWidth + 1, height: 10.5), withAttributes: downArrowAttrs)
            (downText as NSString).draw(in: NSRect(x: textX, y: 11.0, width: textW, height: 10.5), withAttributes: downNumAttrs)
            return true
        }
        img.isTemplate = false
        return img
    }

    private func renderDualLineImage(upText: String, downText: String, width: CGFloat, isAlert: Bool, isDarkMenu: Bool) -> NSImage {
        let size = NSSize(width: width, height: 22)
        let img = NSImage(size: size, flipped: true) { [menuRateFont, menuArrowFont, cachedDualArrowWidth, rightParagraphStyle] rect in
            let font = menuRateFont
            let arrowFont = menuArrowFont
            let normalFg = isAlert ? (isDarkMenu ? NSColor.white : NSColor.black) : NSColor.black
            let upFg = isAlert ? DS.NSColors.statusAnomaly : normalFg
            let rightStyle = rightParagraphStyle

            let upNumAttrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: upFg,
                .paragraphStyle: rightStyle,
            ]
            let upArrowAttrs: [NSAttributedString.Key: Any] = [
                .font: arrowFont,
                .foregroundColor: upFg,
            ]
            let downNumAttrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: normalFg,
                .paragraphStyle: rightStyle,
            ]
            let downArrowAttrs: [NSAttributedString.Key: Any] = [
                .font: arrowFont,
                .foregroundColor: normalFg,
            ]

            let arrowWidth = cachedDualArrowWidth
            let upW = (upText as NSString).size(withAttributes: [.font: font]).width
            let downW = (downText as NSString).size(withAttributes: [.font: font]).width
            let gap: CGFloat = 1.5
            let maxTextW = min(rect.width - arrowWidth - gap - 2, max(upW, downW))
            let contentW = arrowWidth + gap + maxTextW
            let startX = max(1, floor((rect.width - contentW) / 2.0))
            let textX = startX + arrowWidth + gap

            ("↑" as NSString).draw(in: NSRect(x: startX, y: 0.5, width: arrowWidth + 1, height: 10.5), withAttributes: upArrowAttrs)
            (upText as NSString).draw(in: NSRect(x: textX, y: 0.5, width: maxTextW, height: 10.5), withAttributes: upNumAttrs)

            ("↓" as NSString).draw(in: NSRect(x: startX, y: 11.0, width: arrowWidth + 1, height: 10.5), withAttributes: downArrowAttrs)
            (downText as NSString).draw(in: NSRect(x: textX, y: 11.0, width: maxTextW, height: 10.5), withAttributes: downNumAttrs)
            return true
        }
        img.isTemplate = !isAlert
        return img
    }

    private func renderSingleLineImage(text: String, width: CGFloat, isAlert: Bool) -> NSImage {
        let size = NSSize(width: width, height: 22)
        let img = NSImage(size: size, flipped: true) { [singleRateFont, singleArrowFont, cachedSingleArrowWidth, rightParagraphStyle] rect in
            let font = singleRateFont
            let fgColor = isAlert
                ? DS.NSColors.statusAnomaly
                : NSColor.black

            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: fgColor,
                .paragraphStyle: rightParagraphStyle,
            ]
            let arrowFont = singleArrowFont
            let arrowAttrs: [NSAttributedString.Key: Any] = [
                .font: arrowFont,
                .foregroundColor: fgColor,
            ]
            let arrowWidth = cachedSingleArrowWidth
            let textW = min(rect.width - arrowWidth - 2, (text as NSString).size(withAttributes: [.font: font]).width)
            let gap: CGFloat = 1.5
            let contentW = arrowWidth + gap + textW
            let startX = max(1, floor((rect.width - contentW) / 2.0))
            let textX = startX + arrowWidth + gap

            ("↑" as NSString).draw(in: NSRect(x: startX, y: 4.5, width: arrowWidth + 1, height: 14), withAttributes: arrowAttrs)
            (text as NSString).draw(in: NSRect(x: textX, y: 4.5, width: textW, height: 14), withAttributes: attrs)
            return true
        }
        img.isTemplate = !isAlert
        return img
    }
}
