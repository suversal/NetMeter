import AppKit
import SwiftUI

@MainActor
final class StatusBarController: NSObject, NSPopoverDelegate {
    private let appState: AppState
    private let statusItem: NSStatusItem
    private let popover: NSPopover

    private var lastCacheKey: String = ""
    private var eventMonitor: Any?

    init(appState: AppState) {
        self.appState = appState
        self.statusItem = NSStatusBar.system.statusItem(withLength: 68)
        self.popover = NSPopover()
        super.init()

        configurePopover()
        configureStatusButton()

        appState.onMenuBarNeedsRefresh = { [weak self] in
            self?.refreshStatusBarAppearance()
        }
        refreshStatusBarAppearance()
    }

    private func configurePopover() {
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self
        let rootView = PopoverView(
            appState: appState,
            onDismissPopover: { [weak self] in self?.closePopover() }
        )
        let hosting = NSHostingController(rootView: rootView)
        hosting.sizingOptions = [.preferredContentSize]
        popover.contentViewController = hosting
    }

    private func configureStatusButton() {
        guard let button = statusItem.button else { return }
        button.target = self
        button.action = #selector(handleStatusBarClick(_:))
        button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        button.imagePosition = .imageOnly
        button.toolTip = "NetMeter 3.0 — 点击查看公网/局域网流量详情"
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
        let wanMbps = appState.wanUpRate * 8.0 / 1_000_000.0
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
            let upStr = Fmt.menuRate(appState.wanUpRate)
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
        }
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
