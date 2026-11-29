import AppKit
import SwiftUI

/// B1 主面板窗口控制器：采用 .fullSizeContentView + 透明标题栏，侧边栏延伸至顶栏毛玻璃区域
@MainActor
final class DashboardWindowController: NSObject, NSWindowDelegate {
    private let appState: AppState
    private var window: NSWindow?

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
            win.title = "NetMeter 3.0 — 家庭上行流量对账"
            win.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
            win.titlebarAppearsTransparent = true
            win.titleVisibility = .hidden
            win.isMovableByWindowBackground = false
            win.setContentSize(NSSize(width: 1180, height: 760))
            win.minSize = NSSize(width: 1020, height: 650)
            win.isReleasedWhenClosed = false
            win.delegate = self
            win.center()
            self.window = win
        }

        guard let win = window else { return }
        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
        win.orderFrontRegardless()
    }

    func windowDidResize(_ notification: Notification) {
        if let w = window?.contentLayoutRect.width, w > 0 {
            appState.dashboardWindowWidth = w
        }
    }

    func windowWillClose(_ notification: Notification) {
        appState.isDashboardVisible = false
    }
}
