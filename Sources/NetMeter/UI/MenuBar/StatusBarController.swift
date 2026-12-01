import AppKit
import SwiftUI

@MainActor
final class StatusBarController: NSObject, NSPopoverDelegate {
    private let appState: AppState
    private let statusItem: NSStatusItem
    private let popover: NSPopover
    private let hoverCoordinator = InterfaceHoverCoordinator()
    private lazy var detailPanelController = InterfaceDetailPanelController(
        appState: appState,
        coordinator: hoverCoordinator
    )

    private var lastCacheKey: String = ""
    private var eventMonitor: Any?

    init(appState: AppState) {
        self.appState = appState
        self.statusItem = NSStatusBar.system.statusItem(withLength: 68)
        self.popover = NSPopover()
        super.init()

        configurePopover()
        configureStatusButton()

        hoverCoordinator.onFlyoutStateChanged = { [weak self] in
            guard let self else { return }
            self.detailPanelController.syncWithCoordinator(popoverViewController: self.popover.contentViewController)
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

    private func configurePopover() {
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self
    }

    private func ensurePopoverContentLoaded() {
        guard popover.contentViewController == nil else { return }
        let rootView = PopoverView(
            appState: appState,
            hoverCoordinator: hoverCoordinator,
            onDismissPopover: { [weak self] in self?.closePopover() }
        )
        let hosting = NSHostingController(rootView: rootView)
        hosting.sizingOptions = [.preferredContentSize]
        popover.contentViewController = hosting
    }

    private func refreshOpenPopoverSize() {
        guard popover.isShown, let vc = popover.contentViewController else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.popover.isShown else { return }
            vc.view.invalidateIntrinsicContentSize()
            vc.view.layoutSubtreeIfNeeded()
            let fit = vc.view.fittingSize
            if fit.width > 0 && fit.height > 0 {
                self.popover.contentSize = fit
            }
            self.detailPanelController.repositionIfVisible()
        }
    }

    private func configureStatusButton() {
        guard let button = statusItem.button else { return }
        button.target = self
        button.action = #selector(handleStatusBarClick(_:))
        button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        button.imagePosition = .imageOnly
        button.toolTip = "NetMeter — 点击查看实时网速与流量统计"
    }

    @objc private func handleStatusBarClick(_ sender: AnyObject?) {
        togglePopover()
    }

    func togglePopover() {
        if popover.isShown {
            closePopover()
        } else {
            showPopover()
        }
    }

    func showPopover() {
        guard let button = statusItem.button else { return }
        ensurePopoverContentLoaded()
        appState.isPopoverVisible = true
        appState.applyLatestSnapshotToPublishedUI()
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()

        if eventMonitor == nil {
            eventMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
                guard let self, self.popover.isShown else { return }
                self.closePopover()
            }
        }
    }

    func closePopover() {
        hoverCoordinator.dismissImmediately()
        detailPanelController.hide()
        if popover.isShown {
            popover.performClose(nil)
        }
        appState.isPopoverVisible = false
        if let monitor = eventMonitor {
            NSEvent.removeMonitor(monitor)
            eventMonitor = nil
        }
    }

    func popoverDidClose(_ notification: Notification) {
        hoverCoordinator.dismissImmediately()
        detailPanelController.hide()
        appState.isPopoverVisible = false
        if let monitor = eventMonitor {
            NSEvent.removeMonitor(monitor)
            eventMonitor = nil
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

        switch mode {
        case .iconOnly:
            let key = "icon|\(isAlert)"
            guard key != lastCacheKey else { return }
            lastCacheKey = key
            statusItem.length = NSStatusItem.squareLength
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
            let key = "wan|\(upStr)|\(isAlert)"
            guard key != lastCacheKey else { return }
            lastCacheKey = key
            let width: CGFloat = 68
            statusItem.length = width
            button.image = renderSingleLineImage(text: upStr, width: width - 4, isAlert: isAlert)

        case .dualLine:
            let upStr = Fmt.menuRate(appState.menuUpRate)
            let downStr = Fmt.menuRate(appState.menuDownRate)
            let key = "dual|\(upStr)|\(downStr)|\(isAlert)"
            guard key != lastCacheKey else { return }
            lastCacheKey = key
            let width: CGFloat = 68
            statusItem.length = width
            button.image = renderDualLineImage(upText: upStr, downText: downStr, width: width - 4, isAlert: isAlert)

        case .graphAndDualLine:
            let upStr = Fmt.menuRate(appState.menuUpRate)
            let downStr = Fmt.menuRate(appState.menuDownRate)
            let isDarkMenu = button.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let bars = buildMiniSpectrumBars(count: 11)
            let barSig = bars.map { "\(Int($0.upNorm * 15)):\(Int($0.downNorm * 15))" }.joined(separator: ",")
            let key = "gdual|\(upStr)|\(downStr)|\(isAlert)|\(isDarkMenu)|\(appState.settings.accentPalette.rawValue)|\(barSig)"
            guard key != lastCacheKey else { return }
            lastCacheKey = key
            let width: CGFloat = 94
            statusItem.length = width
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
        let sourceHistory = appState.menuRateHistory.isEmpty ? appState.rateHistory : appState.menuRateHistory
        let recent = Array(sourceHistory.suffix(count))
        let padCount = max(0, count - recent.count)
        let useWan = appState.settings.rateScope == .wanOnly

        var raw: [(u: Double, d: Double)] = Array(repeating: (0, 0), count: padCount)
        for pt in recent {
            let u = max(0, useWan ? pt.wanUpRate : pt.totalUpRate)
            let d = max(0, useWan ? pt.wanDownRate : pt.totalDownRate)
            raw.append((u, d))
        }

        let maxU = max(1024.0, (raw.map(\.u).max() ?? 0) * 1.1)
        let maxD = max(1024.0, (raw.map(\.d).max() ?? 0) * 1.1)
        return raw.map { item in
            let un: CGFloat = item.u > 1 ? CGFloat(pow(min(1.0, item.u / maxU), 0.76)) : 0
            let dn: CGFloat = item.d > 1 ? CGFloat(pow(min(1.0, item.d / maxD), 0.76)) : 0
            return (un, dn)
        }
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
        let img = NSImage(size: size, flipped: true) { rect in
            let textFg = isAlert
                ? DS.NSColors.statusAnomaly
                : (isDarkMenu ? NSColor.white : NSColor.black)
            let axisColor = (isDarkMenu ? NSColor.white : NSColor.black).withAlphaComponent(0.24)
            let upBarColor = isAlert ? DS.NSColors.statusAnomaly : DS.NSColors.upload
            let downBarColor = isAlert ? DS.NSColors.statusAnomaly : DS.NSColors.download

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

            // 右侧固定宽度双行等宽数字
            let font = NSFont.monospacedDigitSystemFont(ofSize: 9.0, weight: .medium)
            let arrowFont = NSFont.systemFont(ofSize: 8.5, weight: .semibold)
            let rightStyle = NSMutableParagraphStyle()
            rightStyle.alignment = .right
            rightStyle.lineBreakMode = .byClipping

            let numAttrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: textFg,
                .paragraphStyle: rightStyle,
            ]
            let arrowAttrs: [NSAttributedString.Key: Any] = [
                .font: arrowFont,
                .foregroundColor: textFg,
            ]

            let textOriginX: CGFloat = 25.5
            ("↑" as NSString).draw(in: NSRect(x: textOriginX, y: 0.5, width: 10, height: 10.5), withAttributes: arrowAttrs)
            (upText as NSString).draw(in: NSRect(x: textOriginX + 8, y: 0.5, width: rect.width - textOriginX - 9, height: 10.5), withAttributes: numAttrs)

            ("↓" as NSString).draw(in: NSRect(x: textOriginX, y: 11.0, width: 10, height: 10.5), withAttributes: arrowAttrs)
            (downText as NSString).draw(in: NSRect(x: textOriginX + 8, y: 11.0, width: rect.width - textOriginX - 9, height: 10.5), withAttributes: numAttrs)
            return true
        }
        img.isTemplate = false
        return img
    }

    private func renderDualLineImage(upText: String, downText: String, width: CGFloat, isAlert: Bool) -> NSImage {
        let size = NSSize(width: width, height: 22)
        let img = NSImage(size: size, flipped: true) { rect in
            let font = NSFont.monospacedDigitSystemFont(ofSize: 9.0, weight: .medium)
            let arrowFont = NSFont.systemFont(ofSize: 8.5, weight: .semibold)
            let fgColor = isAlert
                ? DS.NSColors.statusAnomaly
                : NSColor.black

            let rightStyle = NSMutableParagraphStyle()
            rightStyle.alignment = .right
            rightStyle.lineBreakMode = .byClipping

            let numAttrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: fgColor,
                .paragraphStyle: rightStyle,
            ]
            let arrowAttrs: [NSAttributedString.Key: Any] = [
                .font: arrowFont,
                .foregroundColor: fgColor,
            ]

            ("↑" as NSString).draw(in: NSRect(x: 1, y: 0.5, width: 10, height: 10.5), withAttributes: arrowAttrs)
            (upText as NSString).draw(in: NSRect(x: 9, y: 0.5, width: rect.width - 10, height: 10.5), withAttributes: numAttrs)

            ("↓" as NSString).draw(in: NSRect(x: 1, y: 11.0, width: 10, height: 10.5), withAttributes: arrowAttrs)
            (downText as NSString).draw(in: NSRect(x: 9, y: 11.0, width: rect.width - 10, height: 10.5), withAttributes: numAttrs)
            return true
        }
        img.isTemplate = !isAlert
        return img
    }

    private func renderSingleLineImage(text: String, width: CGFloat, isAlert: Bool) -> NSImage {
        let size = NSSize(width: width, height: 22)
        let img = NSImage(size: size, flipped: true) { rect in
            let font = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .medium)
            let fgColor = isAlert
                ? DS.NSColors.statusAnomaly
                : NSColor.black

            let rightStyle = NSMutableParagraphStyle()
            rightStyle.alignment = .right
            rightStyle.lineBreakMode = .byClipping

            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: fgColor,
                .paragraphStyle: rightStyle,
            ]
            let arrowAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 10, weight: .semibold),
                .foregroundColor: fgColor,
            ]
            ("↑" as NSString).draw(in: NSRect(x: 1, y: 4.5, width: 10, height: 14), withAttributes: arrowAttrs)
            (text as NSString).draw(in: NSRect(x: 10, y: 4.5, width: rect.width - 11, height: 14), withAttributes: attrs)
            return true
        }
        img.isTemplate = !isAlert
        return img
    }
}
