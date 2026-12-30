import AppKit
import Darwin
import Foundation

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let db: Database = {
        let args = CommandLine.arguments
        if let idx = args.firstIndex(of: "--db-path"), idx + 1 < args.count {
            return Database(customURL: URL(fileURLWithPath: args[idx + 1]))
        }
        if args.contains("--verify-hover-layout") || (args.contains("--render-v4-screens") && !args.contains("--allow-user-db")) {
            let tmp = FileManager.default.temporaryDirectory
                .appendingPathComponent("netmeter_delegate_tmp_\(ProcessInfo.processInfo.processIdentifier).sqlite")
            return Database(customURL: tmp)
        }
        return Database()
    }()
    lazy var appState = AppState(db: db)
    var statusBarController: StatusBarController?
    var dashboardWindowController: DashboardWindowController?
    var alertManager: AlertManager?

    private var sigtermSource: DispatchSourceSignal?
    private var sigintSource: DispatchSourceSignal?
    private var isTerminatingAfterFlush = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupMainMenu()
        setupSignalHandlers()
        setupSleepObserver()

        dashboardWindowController = DashboardWindowController(appState: appState)
        alertManager = AlertManager(appState: appState)
        statusBarController = StatusBarController(appState: appState)

        setupGlobalHotKey()

        let args = CommandLine.arguments
        if let verifyIdx = args.firstIndex(of: "--verify-hover-layout"), verifyIdx + 1 < args.count {
            NSApp.setActivationPolicy(.accessory)
            let outDir = args[verifyIdx + 1]
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                ScreenCaptureHelper.runHoverLayoutVerificationAndExit(outputDir: outDir)
            }
            return
        }
        if let renderIdx = args.firstIndex(of: "--render-v4-screens"), renderIdx + 1 < args.count {
            NSApp.setActivationPolicy(.accessory)
            let outDir = args[renderIdx + 1]
            appState.start()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                guard let self else { return }
                ScreenCaptureHelper.runAllCapturesAndExit(appState: self.appState, outputDir: outDir)
            }
            return
        }

        // 根据用户设置决定是否作为完整桌面应用显示在程序坞 (Dock) 与 Command+Tab 切换器中（默认 true）
        NSApp.setActivationPolicy(appState.settings.showInDock ? .regular : .accessory)

        appState.start()
        if let idx = args.firstIndex(of: "--open-dashboard") {
            var sec: DashboardSection = .overview
            if idx + 1 < args.count {
                switch args[idx + 1] {
                case "overview": sec = .overview
                case "connections": sec = .connections
                case "apps": sec = .apps
                case "destinations": sec = .destinations
                case "events": sec = .events
                case "history": sec = .history
                case "ai-guard", "ai": sec = .aiGuard
                case "ip-audit", "ip": sec = .ipAudit
                case "control", "network-control": sec = .networkControl
                case "toolbox": sec = .toolbox
                case "report": sec = .report
                case "settings": sec = .settings
                default: sec = .overview
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                self?.dashboardWindowController?.showWindow(section: sec)
            }
        } else if args.contains("--open-popover") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                self?.statusBarController?.showPopover()
            }
        } else if !args.contains("--launched-at-login") && !Self.wasLaunchedAsLoginItem() && appState.settings.showInDock {
            // 用户从访达 / 启动台交互式启动时直接呈现主面板，避免程序坞出现图标却无任何可见窗口反馈
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.20) { [weak self] in
                guard let self else { return }
                self.dashboardWindowController?.showWindow(section: self.appState.selectedDashboardSection)
            }
        }
    }

    private static func wasLaunchedAsLoginItem() -> Bool {
        guard let event = NSAppleEventManager.shared().currentAppleEvent else { return false }
        guard event.eventID == kAEOpenApplication else { return false }
        if let prop = event.paramDescriptor(forKeyword: keyAEPropData) {
            return prop.enumCodeValue == keyAELaunchedAsLogInItem || prop.enumCodeValue == keyAELaunchedAsServiceItem
        }
        return false
    }

    private func setupGlobalHotKey() {
        GlobalHotKeyManager.shared.onHotKeyPressed = { [weak self] in
            self?.statusBarController?.togglePopover()
        }
        let s = appState.settings
        GlobalHotKeyManager.shared.apply(
            enabled: s.globalHotKeyEnabled,
            keyCode: s.globalHotKeyCode,
            modifiers: s.globalHotKeyModifiers
        )
        appState.onHotKeySettingsChanged = { [weak self] in
            guard let self else { return }
            let cfg = self.appState.settings
            GlobalHotKeyManager.shared.apply(
                enabled: cfg.globalHotKeyEnabled,
                keyCode: cfg.globalHotKeyCode,
                modifiers: cfg.globalHotKeyModifiers
            )
        }
    }

    /// 点击程序坞 (Dock) 图标或通过启动器重新唤起应用且当前无可见主窗口时，自动打开主面板
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            dashboardWindowController?.showWindow(section: appState.selectedDashboardSection)
        }
        return true
    }

    /// 退出前采用 AppKit 官方异步推迟机制落盘内存缓冲，附带 2.8s 超时保底杜绝子进程悬挂阻塞退出
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        AIGuardService.emergencyResumeAllFrozenProcessesSync()
        if isTerminatingAfterFlush {
            return .terminateNow
        }
        isTerminatingAfterFlush = true
        GlobalHotKeyManager.shared.unregister()
        appState.toolbox.stopAllActiveOperations()
        appState.aiGuard.loopbackProxy.stop()
        appState.speedTest.cancelTest()
        appState.vpsBenchmark.cancelBenchmark()

        final class ReplyOnceBox: @unchecked Sendable {
            private let lock = NSLock()
            private var replied = false
            func fire() {
                lock.lock()
                let shouldFire = !replied
                replied = true
                lock.unlock()
                if shouldFire {
                    DispatchQueue.main.async {
                        NSApp.reply(toApplicationShouldTerminate: true)
                    }
                }
            }
        }
        let once = ReplyOnceBox()
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.8) {
            once.fire()
        }
        appState.collector.shutdownAndFlush {
            once.fire()
        }
        return .terminateLater
    }

    private func setupMainMenu() {
        let mainMenu = NSMenu()

        // 1. 应用菜单
        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "打开主窗口", action: #selector(openMainWindow), keyEquivalent: "o")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "设置…", action: #selector(openSettings), keyEquivalent: ",")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "退出 NetMeter", action: #selector(quitApp), keyEquivalent: "q")
        appMenuItem.submenu = appMenu

        // 2. 编辑菜单
        let editMenuItem = NSMenuItem()
        mainMenu.addItem(editMenuItem)
        let editMenu = NSMenu(title: "编辑")
        editMenu.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "重做", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu

        // 3. A10 导航与快捷操作菜单（⌘1…⌘7、⌘F、⌘K）
        let navMenuItem = NSMenuItem()
        mainMenu.addItem(navMenuItem)
        let navMenu = NSMenu(title: "导航")
        navMenu.addItem(withTitle: "概览", action: #selector(switchTab1), keyEquivalent: "1")
        navMenu.addItem(withTitle: "实时连接", action: #selector(switchTab2), keyEquivalent: "2")
        navMenu.addItem(withTitle: "应用", action: #selector(switchTab3), keyEquivalent: "3")
        navMenu.addItem(withTitle: "去向", action: #selector(switchTab4), keyEquivalent: "4")
        navMenu.addItem(withTitle: "事件", action: #selector(switchTab5), keyEquivalent: "5")
        navMenu.addItem(withTitle: "历史", action: #selector(switchTab6), keyEquivalent: "6")
        navMenu.addItem(withTitle: "AI 护航", action: #selector(switchTabAIGuard), keyEquivalent: "7")
        navMenu.addItem(withTitle: "IP 体检", action: #selector(switchTab7), keyEquivalent: "8")
        navMenu.addItem(withTitle: "网络控制", action: #selector(switchTab8), keyEquivalent: "9")
        navMenu.addItem(withTitle: "工具箱", action: #selector(switchTab9), keyEquivalent: "t")
        navMenu.addItem(withTitle: "报告", action: #selector(switchTab10), keyEquivalent: "0")
        navMenu.addItem(.separator())
        navMenu.addItem(withTitle: "筛选…", action: #selector(focusSearchField), keyEquivalent: "f")
        navMenu.addItem(withTitle: "命令面板…", action: #selector(openCommandPalette), keyEquivalent: "k")
        navMenuItem.submenu = navMenu

        // 4. 窗口菜单
        let windowMenuItem = NSMenuItem()
        mainMenu.addItem(windowMenuItem)
        let windowMenu = NSMenu(title: "窗口")
        windowMenu.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenu.addItem(withTitle: "最小化", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenuItem.submenu = windowMenu

        NSApp.mainMenu = mainMenu
    }

    @objc private func openMainWindow() { appState.openDashboard(section: .overview) }
    @objc private func openSettings() { appState.openDashboard(section: .settings) }
    @objc private func switchTab1() { appState.openDashboard(section: .overview) }
    @objc private func switchTab2() { appState.openDashboard(section: .connections) }
    @objc private func switchTab3() { appState.openDashboard(section: .apps) }
    @objc private func switchTab4() { appState.openDashboard(section: .destinations) }
    @objc private func switchTab5() { appState.openDashboard(section: .events) }
    @objc private func switchTab6() { appState.openDashboard(section: .history) }
    @objc private func switchTabAIGuard() { appState.openDashboard(section: .aiGuard) }
    @objc private func switchTab7() { appState.openDashboard(section: .ipAudit) }
    @objc private func switchTab8() { appState.openDashboard(section: .networkControl) }
    @objc private func switchTab9() { appState.openDashboard(section: .toolbox) }
    @objc private func switchTab10() { appState.openDashboard(section: .report) }

    @objc private func focusSearchField() {
        if !appState.isDashboardVisible {
            appState.openDashboard(section: .apps)
        }
        appState.searchFocusTrigger &+= 1
    }

    @objc private func openCommandPalette() {
        if !appState.isDashboardVisible {
            appState.openDashboard(section: appState.selectedDashboardSection)
        }
        appState.isCommandPalettePresented.toggle()
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }

    private func setupSleepObserver() {
        let wsnc = NSWorkspace.shared.notificationCenter
        wsnc.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.appState.collector.flushPendingAsync()
            }
        }
        wsnc.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.appState.collector.handleSystemDidWake()
                self.appState.aiGuard.handleSystemDidWake(diagnostics: self.appState.diagnostics)
                self.appState.diagnostics.refreshNetworkAndIPs(force: false)
                self.appState.networkControl.refreshAllAsync()
            }
        }
    }

    private func setupSignalHandlers() {
        signal(SIGTERM, SIG_IGN)
        signal(SIGINT, SIG_IGN)

        let collector = appState.collector
        let termSrc = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global(qos: .userInitiated))
        termSrc.setEventHandler {
            AIGuardService.emergencyResumeAllFrozenProcessesSync()
            collector.flushForSignalExitOnBackground()
            _exit(0)
        }
        termSrc.resume()
        sigtermSource = termSrc

        let intSrc = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global(qos: .userInitiated))
        intSrc.setEventHandler {
            AIGuardService.emergencyResumeAllFrozenProcessesSync()
            collector.flushForSignalExitOnBackground()
            _exit(0)
        }
        intSrc.resume()
        sigintSource = intSrc
    }
}
