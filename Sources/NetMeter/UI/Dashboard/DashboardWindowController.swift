import AppKit
import SwiftUI

/// B1 主面板窗口控制器：采用 .fullSizeContentView + 透明标题栏，侧边栏延伸至顶栏毛玻璃区域
@MainActor
final class DashboardWindowController: NSObject, NSWindowDelegate {
    private static let frameAutosaveKey = "NetMeterMainDashboardWindow"

    private let appState: AppState
    private var window: NSWindow?
    private var topBarDragDownEvent: NSEvent?
    private var topBarDragInitiated: Bool = false
    private var mouseEventMonitor: Any?

    init(appState: AppState) {
        self.appState = appState
        super.init()

        appState.onOpenDashboardRequested = { [weak self] section, focusProc in
            self?.showWindow(section: section, focusProcess: focusProc)
        }
    }

    func showWindow(section: DashboardSection = .overview, focusProcess: String? = nil) {
        appState.selectedDashboardSection = section
        if let focusProcess {
            appState.focusedAppProcess = focusProcess
        }
        appState.isDashboardVisible = true

        if window == nil {
            let contentView = DashboardView(appState: appState)
            let hosting = NSHostingController(rootView: contentView)
            let win = NSWindow(contentViewController: hosting)
            win.title = "NetMeter — 实时流量监控与网络护航"
            win.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
            win.collectionBehavior.insert(.fullScreenPrimary)
            win.toolbar = nil
            win.titlebarAppearsTransparent = true
            win.titleVisibility = .hidden
            win.isMovableByWindowBackground = false
            win.setContentSize(NSSize(width: 1180, height: 760))
            win.minSize = NSSize(width: 1020, height: 650)
            win.isReleasedWhenClosed = false
            win.delegate = self

            let hasSavedFrame = UserDefaults.standard.string(forKey: "NSWindow Frame \(Self.frameAutosaveKey)") != nil
            let restored = hasSavedFrame ? win.setFrameUsingName(Self.frameAutosaveKey) : false
            win.setFrameAutosaveName(Self.frameAutosaveKey)

            let mouseLoc = NSEvent.mouseLocation
            let activeMouseScreen = NSScreen.screens.first(where: { NSMouseInRect(mouseLoc, $0.frame, false) })
                ?? NSScreen.main
                ?? NSScreen.screens.first

            if !restored {
                if let scr = activeMouseScreen {
                    let vf = scr.visibleFrame
                    let w = min(max(win.frame.width, win.minSize.width), vf.width)
                    let h = min(max(win.frame.height, win.minSize.height), vf.height)
                    let x = round(vf.midX - w / 2)
                    let y = round(vf.midY - h / 2)
                    win.setFrame(NSRect(x: x, y: y, width: w, height: h), display: false)
                } else {
                    win.center()
                }
            } else {
                let targetScreen = NSScreen.screens.first(where: { $0.visibleFrame.intersects(win.frame) })
                    ?? activeMouseScreen
                if let scr = targetScreen {
                    let clamped = Self.clampedFrame(win.frame, minSize: win.minSize, within: scr.visibleFrame)
                    if clamped != win.frame {
                        win.setFrame(clamped, display: false)
                    }
                }
            }
            self.window = win
            self.installTopBarDragMonitorIfNeeded()
        }

        guard let win = window else { return }
        let wasVisible = win.isVisible
        if win.isMiniaturized {
            win.deminiaturize(nil)
        }
        NSApp.activate(ignoringOtherApps: true)
        if !wasVisible && !DS.Motion.shouldReduceMotion {
            win.alphaValue = 0
            win.makeKeyAndOrderFront(nil)
            win.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.22
                ctx.timingFunction = DS.Motion.smoothEaseOutTimingFunction
                win.animator().alphaValue = 1
            }
        } else {
            win.alphaValue = 1
            win.makeKeyAndOrderFront(nil)
            win.orderFrontRegardless()
        }
    }

    private static func clampedFrame(_ rect: NSRect, minSize: NSSize, within visibleFrame: NSRect) -> NSRect {
        let w = min(max(rect.width, minSize.width), visibleFrame.width)
        let h = min(max(rect.height, minSize.height), visibleFrame.height)
        let x = min(max(rect.origin.x, visibleFrame.minX), visibleFrame.maxX - w)
        let y = min(max(rect.origin.y, visibleFrame.minY), visibleFrame.maxY - h)
        return NSRect(x: round(x), y: round(y), width: round(w), height: round(h))
    }

    func windowDidResize(_ notification: Notification) {
        if let w = window?.contentLayoutRect.width, w > 0 {
            let bucketW: CGFloat = w < 1080 ? 1020 : (w < 1100 ? 1090 : 1180)
            if appState.dashboardWindowWidth != bucketW {
                appState.dashboardWindowWidth = bucketW
            }
        }
    }

    func windowDidMiniaturize(_ notification: Notification) {
        appState.isDashboardVisible = false
    }

    func windowDidDeminiaturize(_ notification: Notification) {
        appState.isDashboardVisible = true
    }

    private func installTopBarDragMonitorIfNeeded() {
        guard mouseEventMonitor == nil else { return }
        mouseEventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]) { [weak self] event in
            guard let self, let win = self.window, event.window === win else {
                return event
            }
            // 原生全屏模式下无需窗口移动
            if win.styleMask.contains(.fullScreen) {
                self.topBarDragDownEvent = nil
                self.topBarDragInitiated = false
                return event
            }

            switch event.type {
            case .leftMouseDown:
                self.topBarDragInitiated = false
                let loc = event.locationInWindow
                let h = win.frame.height
                // 覆盖顶部 50pt 统一工具栏 + 下方 42pt 二级水平 Tab 栏（共顶部 94pt 区域）及左侧边栏头部
                let inTopHeaderOrTabStrip = loc.y >= (h - 94)
                guard inTopHeaderOrTabStrip else {
                    self.topBarDragDownEvent = nil
                    return event
                }
                // 排除右上角红黄绿窗口控制按钮区及搜索文本输入框（保留框选文字能力）
                if loc.x < 78 && loc.y >= (h - 36) {
                    self.topBarDragDownEvent = nil
                    return event
                }
                if let contentView = win.contentView,
                   let hit = contentView.hitTest(loc),
                   (hit is NSText || hit is NSTextField || hit is NSSearchField) {
                    self.topBarDragDownEvent = nil
                    return event
                }
                self.topBarDragDownEvent = event
                return event

            case .leftMouseDragged:
                guard !self.topBarDragInitiated, let down = self.topBarDragDownEvent else {
                    return event
                }
                let dx = event.locationInWindow.x - down.locationInWindow.x
                let dy = event.locationInWindow.y - down.locationInWindow.y
                if hypot(dx, dy) >= 4.0 {
                    self.topBarDragInitiated = true
                    self.topBarDragDownEvent = nil
                    win.performDrag(with: down)
                    return nil
                }
                return event

            case .leftMouseUp:
                self.topBarDragDownEvent = nil
                self.topBarDragInitiated = false
                return event

            default:
                return event
            }
        }
    }

    private func removeTopBarDragMonitor() {
        if let mon = mouseEventMonitor {
            NSEvent.removeMonitor(mon)
            mouseEventMonitor = nil
        }
        topBarDragDownEvent = nil
        topBarDragInitiated = false
    }

    func windowWillClose(_ notification: Notification) {
        removeTopBarDragMonitor()
        appState.isDashboardVisible = false
        appState.toolbox.stopVisualMTR()
        appState.vpsBenchmark.cancelBenchmark()
        // 关闭主窗口后异步释放重型多页签 SwiftUI + Swift Charts 视图树与 Metal 纹理，大幅降低后台常驻内存
        let closingWin = window
        window = nil
        DispatchQueue.main.async {
            closingWin?.contentViewController = nil
        }
    }
}
