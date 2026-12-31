import AppKit
import AudioBridge
import SwiftUI
import Synchronization
import UserNotifications

@main
struct DeskBlendApp {
    static let permissionsArgument = "--show-permissions"

    @MainActor static func openInstance(at url: URL, configuration: NSWorkspace.OpenConfiguration) async throws -> pid_t {
        guard url.pathExtension == "app" else { throw CocoaError(.fileNoSuchFile) }
        let instance = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
        return instance.processIdentifier
    }

    @MainActor static func main() {
        if CommandLine.arguments.dropFirst().elementsEqual(["--audio-microphone"]) {
            exit(DBAudioPublisherMain())
        }
        if CommandLine.arguments.contains(PermissionProbe.argument) {
            exit(PermissionProbe.encode(.current()))
        }
        #if DEBUG
        if CommandLine.arguments.contains("--check-scratch-vault") {
            do {
                try LocalVault.checkIsolatedStorage()
                print("Isolated Keychain identity and trust round trip OK · test records removed")
            } catch { print(error.localizedDescription); exit(EXIT_FAILURE) }
            return
        }
        #endif
        if CommandLine.arguments.contains("--self-check") {
            exit(Diagnostics.run() ? EXIT_SUCCESS : EXIT_FAILURE)
        }
        let app = NSApplication.shared
        if Bundle.main.object(forInfoDictionaryKey: "DeskBlendPersonal") as? Bool == true {
            let update = LocalUpdate(source: Bundle.main.bundleURL.resolvingSymlinksInPath(),
                                     target: LocalUpdate.installed)
            if update.shouldOffer {
                let installer = UpdateController(update)
                app.delegate = installer
                withExtendedLifetime(installer) { app.run() }
                return
            }
        }
        let delegate = AppDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, UNUserNotificationCenterDelegate {
    private var item: NSStatusItem?
    private var window: NSWindow?
    private var model: AppModel!
    private let readDisplays: @MainActor () -> DisplaySnapshot
    private var lastDisplays: DisplaySnapshot
    var readParameters: (@MainActor () -> DisplayParameters?)?
    private var lastParameters: DisplayParameters?
    private var displayRefresh: Timer?
    private var refreshAfter: TimeInterval = 0
    private var displayRetry: TimeInterval = 0.3
    private var lastInvitation: [String: TimeInterval] = [:]
    private var entryPin: String?
    private var entryAlert: String?
    private var menuTransfer: UUID?
    private static let cableID = "deskblend.cable"
    private static let pairAction = "deskblend.start"
    private static let ignoreAction = "deskblend.ignore"
    private var statusImages: [String: NSImage] = [:]
    private weak var statusButton: NSButton?
    private var displayedStatus: Status?

    nonisolated private static let displayGeneration = Mutex<UInt64>(0)
    nonisolated private static let reconfigured: CGDisplayReconfigurationCallBack = { _, flags, _ in
        AppDelegate.displayGeneration.withLock { $0 &+= 1 }
        guard !flags.contains(.beginConfigurationFlag) else { return }
        // If AppKit reported its update first, recheck mode-only changes once
        // Quartz has finished. Several displays can share a single recheck.
        Task { @MainActor in
            guard let app = NSApp?.delegate as? AppDelegate, app.readParameters != nil,
                  app.lastParameters?.generation != AppDelegate.displayGeneration.withLock({ $0 }) else { return }
            app.screenChange()
        }
    }

    private struct Status: Equatable {
        let symbol: String
        let title: String
        let peer: String?
        let route: String?
        let microphone: Bool
        let showLatency: Bool
        let latency: AppModel.LatencyReading
    }

    init(model: AppModel? = nil, readDisplays: @escaping @MainActor () -> DisplaySnapshot = DisplaySnapshot.current) {
        self.model = model
        self.readDisplays = readDisplays
        self.lastDisplays = readDisplays()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        #if DEBUG
        if let index = CommandLine.arguments.firstIndex(of: "--render-pages"),
           index + 1 < CommandLine.arguments.count {
            let directory = URL(fileURLWithPath: CommandLine.arguments[index + 1], isDirectory: true)
            Task { await VisualCheck.render(to: directory) }
            return
        }
        #endif
        if model == nil { model = AppModel() }
        if CommandLine.arguments.contains(DeskBlendApp.permissionsArgument) { model.page = .permissions }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.imagePosition = .imageLeading
        item.button?.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        item.menu = NSMenu()
        item.menu?.autoenablesItems = false
        item.menu?.delegate = self
        self.item = item
        model.onUpdate = { [weak self] in self?.updateStatus() }
        model.onAlert = { [weak self] peer, cable in self?.notify(peer, cable: cable) }
        model.onClearAlert = { id in
            guard Bundle.main.bundleIdentifier == "local.deskblend.DeskBlend" else { return }
            let center = UNUserNotificationCenter.current()
            center.removePendingNotificationRequests(withIdentifiers: [id])
            center.removeDeliveredNotifications(withIdentifiers: [id])
        }
        NSApp.mainMenu = Self.makeMainMenu(for: model)
        installAlerts()
        observeSystem()
        if !lastDisplays.isUsable { screenChange() }
        model.windows.preparePointerPanel()
        model.launch()
        updateStatus()
        showWindow()
    }

    static func makeMainMenu(for model: AppModel) -> NSMenu {
        let main = NSMenu()
        let app = NSMenu()
        let appItem = NSMenuItem()
        main.addItem(appItem)
        appItem.submenu = app
        app.addItem(withTitle: "关于 DeskBlend", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        app.addItem(.separator())
        app.addItem(withTitle: "隐藏 DeskBlend", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        app.addItem(withTitle: "最小化", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        app.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        // Give ⌘W a second key equivalent without duplicating its visible menu item.
        let close = app.addItem(withTitle: "关闭当前窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "")
        close.isHidden = true
        close.allowsKeyEquivalentWhenHidden = true
        let quit = app.addItem(withTitle: "退出 DeskBlend", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "")
        model.onQuitShortcutChanged = { [weak close, weak quit] terminate in
            close?.keyEquivalent = terminate ? "" : "q"
            quit?.keyEquivalent = terminate ? "q" : ""
        }
        model.onQuitShortcutChanged?(model.quitOnCommandQ)
        let edit = NSMenu(title: "编辑")
        let editItem = NSMenuItem()
        main.addItem(editItem)
        editItem.submenu = edit
        edit.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        return main
    }

    func observeWorkspace(_ workspace: NotificationCenter) {
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification,
                     NSWorkspace.sessionDidResignActiveNotification] {
            workspace.addObserver(self, selector: #selector(suspend), name: name, object: nil)
        }
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification,
                     NSWorkspace.sessionDidBecomeActiveNotification] {
            workspace.addObserver(self, selector: #selector(resume), name: name, object: nil)
        }
    }

    private func observeSystem() {
        observeWorkspace(NSWorkspace.shared.notificationCenter)
        let distributed = DistributedNotificationCenter.default()
        distributed.addObserver(self, selector: #selector(lockScreen), name: .init("com.apple.screenIsLocked"), object: nil)
        distributed.addObserver(self, selector: #selector(unlockScreen), name: .init("com.apple.screenIsUnlocked"), object: nil)
        observeDisplayConfiguration()
        NotificationCenter.default.addObserver(self, selector: #selector(screenChange),
                                                name: NSApplication.didChangeScreenParametersNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(profileChange),
                                                name: NSScreen.colorSpaceDidChangeNotification, object: nil)
    }
    @objc private func lockScreen() { model.reportedLock(true) }
    @objc private func unlockScreen() { model.reportedLock(false) }
    @objc private func suspend(_ note: Notification) {
        switch note.name {
        case NSWorkspace.screensDidSleepNotification: model.suspend(.display)
        case NSWorkspace.sessionDidResignActiveNotification: model.suspend(.inactive)
        default: model.suspend()
        }
    }
    @objc private func resume(_ note: Notification) {
        switch note.name {
        case NSWorkspace.screensDidWakeNotification: model.resume(.display)
        case NSWorkspace.sessionDidBecomeActiveNotification: model.resume(.inactive)
        default: model.resume()
        }
    }
    @objc private func profileChange() { model.colorSync.displaysChanged() }

    func observeDisplayConfiguration() {
        // Fall back to a full read for every notification if registration fails.
        guard readParameters == nil, CGDisplayRegisterReconfigurationCallback(Self.reconfigured, nil) == .success else { return }
        readParameters = { DisplayParameters.current(generation: AppDelegate.displayGeneration.withLock { $0 }) }
    }

    private func checkDisplays() -> Bool {
        let current = model.links.measure(.displays) {
            let next = readParameters?()
            defer { lastParameters = next }
            // Always read Quartz at the start and end of a burst, and on
            // any event we cannot identify as one more EDR step.
            if displayRefresh != nil, !model.desk.session.displayChangePending, lastDisplays.modes != nil,
               let previous = lastParameters, let next, next.generation == previous.generation,
               next.panels == previous.panels, next.headroom != previous.headroom {
                return lastDisplays
            }
            let sample = readDisplays()
            // Retry an incomplete read once, synchronously. Never mask a change
            // already visible in the routing coordinates or delay a stop.
            if sample.screens.isEmpty && (sample.modes == nil || sample.modes == lastDisplays.modes) ||
                sample.modes == nil && Monitor.sameLayout(sample.screens, as: lastDisplays.screens) {
                return readDisplays()
            }
            return sample
        }
        let changed = !current.matches(lastDisplays) ||
            (!model.desk.session.displayChangePending && !Monitor.sameLayout(current.screens, as: model.desk.screens))
        lastDisplays = current
        guard changed else { return false }
        if model.desk.session.displayChangePending { return current.isUsable }
        model.desk.session.displayChangePending = true
        model.cancelEdge()
        model.desk.session.stop(now: model.now, reason: .layout)
        return true
    }

    @objc func screenChange() {
        // AppKit also posts this on every step of an EDR transition. Stopping
        // even an idle session resets the edge push and its cooldown.
        let changed = checkDisplays()
        let now = model.now
        refreshAfter = now + 0.3
        if changed {
            displayRefresh?.invalidate()
            model.brightnessSync.displaysChanged()
        } else if displayRefresh != nil { return }
        // Ordinary ramps may extend the quiet period up to one second. A real
        // change keeps its 300 ms recheck even if further EDR updates arrive.
        scheduleRefresh(by: changed ? refreshAfter : now + 1)
    }

    private func scheduleRefresh(by deadline: TimeInterval) {
        // AppKit can run a nested loop without draining main-actor tasks.
        let delay = max(0, min(refreshAfter, deadline) - model.now)
        let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshDisplays(by: deadline) }
        }
        displayRefresh = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func refreshDisplays(by deadline: TimeInterval) {
        guard model.now >= min(refreshAfter, deadline) else { return scheduleRefresh(by: deadline) }
        displayRefresh = nil
        _ = checkDisplays()
        // The final notification can precede Quartz becoming readable. Keep
        // both directions blocked until a verified layout replaces the old one.
        guard lastDisplays.isUsable else {
            refreshAfter = model.now + displayRetry
            displayRetry = min(5, displayRetry * 2)
            return scheduleRefresh(by: refreshAfter)
        }
        displayRetry = 0.3
        if !Monitor.sameLayout(lastDisplays.screens, as: model.desk.screens) {
            model.desk.updateScreens(lastDisplays.screens)
        }
        model.desk.session.displayChangePending = false
        model.colorSync.displaysChanged()
        model.brightnessSync.displaysChanged()
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        if let model, model.desk.session.role == .requesting, model.desk.inputAllowed() {
            let ready = NSApp.isActive && NSWorkspace.shared.frontmostApplication == .current
            model.desk.session.activationChanged(active: true, frontmost: ready, now: model.now)
        }
        if let model, model.desk.session.role == .driving {
            // park() checked live grants immediately before capture. The
            // fallback tick may also have completed before this notification.
            model.pollPermissions()
            return
        }
        model?.refreshPermissions()
        if model?.page == .permissions { model?.reviewPermissions() }
        model?.refreshNotifications()
        if let model, model.page == .access {
            Task { await model.access.login.refresh() }
        }
    }
    func applicationDidResignActive(_ notification: Notification) {
        model?.cancelEdge()
        model?.access.control.cancel(.focus)
        if let model { model.desk.session.activationChanged(active: false, frontmost: false, now: model.now) }
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model else { return .terminateNow }
        let update = UpdateRequest(directory: LocalUpdate.workDirectory(for: Bundle.main.bundleURL), pid: getpid())
        if update.shouldDelay(model) { return .terminateCancel }
        model.terminate()
        let cleanup = model.exchange.files.cleanup
        guard cleanup.pending else { return .terminateNow }
        Task {
            await cleanup.drain()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
    func applicationWillTerminate(_ notification: Notification) {
        if readParameters != nil {
            CGDisplayRemoveReconfigurationCallback(Self.reconfigured, nil)
            readParameters = nil
        }
        displayRefresh?.invalidate()
        model?.terminate()
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showWindow()
        return true
    }

    @objc private func showWindow() {
        guard let model else { return }
        if window == nil {
            let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 910, height: 705),
                               styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                               backing: .buffered, defer: false)
            win.title = "DeskBlend"
            win.titleVisibility = .hidden
            win.titlebarAppearsTransparent = true
            win.isReleasedWhenClosed = false
            win.isMovableByWindowBackground = false
            win.contentView = NSHostingView(rootView: RootView(model: model))
            win.setContentSize(.init(width: 910, height: 705))
            win.contentMinSize = .init(width: 838, height: 622)
            win.center()
            win.setFrameAutosaveName("DeskBlend.main")
            NotificationCenter.default.addObserver(self, selector: #selector(visibilityChanged),
                name: NSWindow.didChangeOcclusionStateNotification, object: win)
            window = win
        }
        guard let window else { return }
        model.refreshPermissions()
        model.windows.willShow(window, asMain: true)
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func visibilityChanged(_ notification: Notification) {
        guard let window else { return }
        model.windowVisible = window.occlusionState.contains(.visible)
    }

    private func updateStatus() {
        guard let button = item?.button else { return }
        configureStatusButton(button)
    }

    func configureStatusButton(_ button: NSButton) {
        guard let model else { return }
        let symbol: String = switch model.desk.session.role {
        case .driving: "cursorarrow.motionlines"
        case .receiving: "arrow.down.left.and.arrow.up.right"
        default: model.links.confirmation != nil || model.cable != nil ? "bell.badge" : "display.2"
        }
        let peer = model.links.online
        let status = Status(symbol: symbol, title: peer == nil ? model.serviceTitle : model.sessionTitle,
                            peer: peer?.name, route: peer?.route.kind.rawValue,
                            microphone: model.audio.report.recording, showLatency: model.showLatency,
                            latency: model.showLatency || peer != nil ? model.latencyReading : .unavailable)
        guard button !== statusButton || status != displayedStatus else { return }
        statusButton = button
        displayedStatus = status
        let image = statusImages[symbol] ?? {
            let image = NSImage(systemSymbolName: symbol, accessibilityDescription: "DeskBlend")!
            statusImages[symbol] = image
            return image
        }()
        if button.image !== image {
            button.image = image
        }
        let latency = status.latency.text
        let text = (status.microphone ? " ●" : "") + (status.showLatency ? " " + latency : "")
        if button.title != text { button.title = text }
        let toolTip = [status.title, status.peer, status.route, status.microphone ? "正在共享本机麦克风" : nil,
                       peer == nil ? nil : latency].compactMap { $0 }.joined(separator: " · ")
        if button.toolTip != toolTip { button.toolTip = toolTip }
    }

    func menuWillOpen(_ menu: NSMenu) {
        menu.removeAllItems()
        func add(_ title: String, _ action: Selector? = nil, key: String = "") {
            let entry = menu.addItem(withTitle: title, action: action, keyEquivalent: key)
            entry.target = self
            entry.isEnabled = action != nil
        }
        if model.reopening { add("正在重新打开 DeskBlend…"); return }
        add(model.links.online.map { "\($0.name) · \($0.route.kind.rawValue) · \(model.latencyText)" } ?? model.serviceTitle)
        add(model.sessionTitle)
        menu.addItem(.separator())
        if model.links.confirmation != nil {
            add("核对配对码…", #selector(openConnection))
        } else if let peer = model.cable {
            entryPin = peer.pin
            entryAlert = model.alertID
            add("与 \(peer.name) 开始配对…", #selector(pair))
            add("忽略本次插线", #selector(ignoreCable))
        } else if !model.running {
            add(model.startTitle, #selector(discover))
        } else if model.links.needsPairing != nil {
            add("重新配对…", #selector(openConnection))
        } else if model.links.online == nil && model.hasPair {
            add("立即重试", #selector(retry))
        } else if !model.hasPair {
            add("取消查找", #selector(cancelSearch))
        }
        let wake = model.access.wake
        if let peer = model.links.trusted {
            if wake.status == .waiting {
                add("正在唤醒 \(peer.name)…")
            } else if wake.canWake {
                switch wake.status {
                case .timedOut: add("唤醒超时，30 秒内未收到响应")
                case .noRoute: add("唤醒失败，未找到匹配的局域网")
                case .failed: add("唤醒失败，未能发送唤醒包")
                case .displayFailed: add("唤醒失败，未能点亮对端屏幕")
                case .idle, .waiting, .connected: break
                }
                add("唤醒 \(peer.name)", #selector(wakePeer))
            }
        }
        if let offer = model.access.control.offer {
            add("控制对端\(offer.surface.title)…", #selector(controlLogin))
        }
        if model.desk.session.enabled {
            if model.desk.session.role != .local { add("返回本机", #selector(returnHome)) }
            else if model.desk.session.localCapture { add("控制对端", #selector(drive)) }
        }
        if !model.inputRequested && !model.probe.isActive { add("开启输入共享", #selector(enableInput)) }
        if model.inputRequested { add("关闭输入共享", #selector(disableInput)) }
        add("音频共享…", #selector(openAudio))
        if model.audio.enabled(.input) {
            if model.audio.report.recording { add("正在共享本机麦克风") }
            add(model.audio.muted ? "取消共享麦克风静音" : "静音共享麦克风", #selector(toggleMicrophone))
        }
        let files = model.exchange.files
        menuTransfer = files.active.first?.offer.id ?? files.waitingOffer
        if menuTransfer != nil {
            add(files.active.first?.summary ?? "等待传输下一项…", #selector(openExchange))
            add("取消文件传输", #selector(cancelTransfer))
        } else {
            add("剪贴板与文件…", #selector(openExchange))
        }
        if model.inputRequested || model.probe.isActive || model.exchangeChoice != .off || model.colorSync.options.enabled ||
            model.brightnessSync.options.enabled || model.audio.anyEnabled || model.access.edgeLockEnabled {
            add(model.sharing && model.desk.session.localCapture ? "停止全部共享    ⌃⌥Esc" : "停止共享与检测", #selector(stopInput))
        }
        menu.addItem(.separator())
        add("打开 DeskBlend…", #selector(showWindow), key: ",")
        add("屏幕排列…", #selector(openLayout))
        add("色温与亮度同步…", #selector(openColorSync))
        add("登录与唤醒…", #selector(openAccess))
        menu.addItem(.separator())
        add("退出 DeskBlend", #selector(quit), key: model.quitOnCommandQ ? "q" : "")
    }

    @objc private func openConnection() { model.page = .connection; showWindow() }
    @objc private func openLayout() { model.page = .layout; showWindow() }
    @objc private func openColorSync() { model.page = .colorSync; showWindow() }
    @objc private func openAudio() { model.page = .audio; showWindow() }
    @objc private func toggleMicrophone() { model.audio.setMuted(!model.audio.muted) }
    @objc private func openExchange() { model.page = .exchange; showWindow() }
    @objc private func openAccess() { model.page = .access; showWindow() }
    @objc private func controlLogin() { model.showController() }
    @objc private func wakePeer() { model.wakePeer() }
    @objc private func cancelTransfer() {
        let files = model.exchange.files
        if let menuTransfer, files.waitingOffer == menuTransfer || files.active.contains(where: { $0.offer.id == menuTransfer }) {
            files.cancel(menuTransfer)
        }
    }
    @objc private func pair() {
        guard let entryPin, let entryAlert, model.currentAlert(entryAlert, pin: entryPin) else { return }
        model.pair(entryPin)
        openConnection()
    }
    @objc private func ignoreCable() {
        guard let entryPin, let entryAlert, model.currentAlert(entryAlert, pin: entryPin) else { return }
        model.cable = nil
        updateStatus()
    }
    @objc private func retry() { model.retryConnection() }
    @objc private func cancelSearch() { if !model.hasPair { model.stopDiscovery() } }
    @objc private func discover() { model.startDiscovery(); openConnection() }
    @objc private func drive() { model.desk.session.takeOver(now: model.now) }
    @objc private func returnHome() { model.desk.session.stop(now: model.now) }
    @objc private func stopInput() { model.stopAllSharing() }
    @objc private func disableInput() { model.setSharing(false) }
    @objc private func enableInput() { model.setSharing(true); if !model.sharing { showWindow() } }
    @objc private func quit() { NSApp.terminate(nil) }

    private func installAlerts() {
        guard Bundle.main.bundleIdentifier == "local.deskblend.DeskBlend" else { return }
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        // All notifications in this app are short-lived invitations.
        center.removeAllPendingNotificationRequests()
        center.removeAllDeliveredNotifications()
        let pair = UNNotificationAction(identifier: Self.pairAction, title: "开始配对", options: [.foreground, .authenticationRequired])
        let ignore = UNNotificationAction(identifier: Self.ignoreAction, title: "忽略", options: [])
        center.setNotificationCategories([UNNotificationCategory(identifier: Self.cableID,
            actions: [pair, ignore], intentIdentifiers: [], options: [])])
    }
    private func notify(_ peer: NearbyPeer, cable: Bool) {
        guard model.notifications == .on, let id = model.alertID else { return }
        if !cable, model.now - (lastInvitation[peer.pin] ?? -100) < 20 { return }
        if !cable { lastInvitation[peer.pin] = model.now }
        let content = UNMutableNotificationContent()
        content.title = cable ? "发现通过线缆连接的 Mac" : "收到配对请求"
        content.body = cable ? "\(peer.name) · \(peer.route.kind.rawValue)" : "在两台 Mac 上核对与 \(peer.name) 的配对码。"
        if cable { content.categoryIdentifier = Self.cableID }
        content.userInfo = ["pin": peer.pin]
        let request = UNNotificationRequest(identifier: id, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { _ in }
    }
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        let id = notification.request.identifier
        let pin = notification.request.content.userInfo["pin"] as? String
        let current = await MainActor.run { [weak self] in
            guard let self, let pin else { return false }
            return self.model?.currentAlert(id, pin: pin) == true
        }
        return current ? [.banner, .list] : []
    }
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let action = response.actionIdentifier
        let id = response.notification.request.identifier
        let pin = response.notification.request.content.userInfo["pin"] as? String
        DispatchQueue.main.async { [weak self] in
            guard let self, let model = self.model, let pin, model.currentAlert(id, pin: pin) else { return }
            if action == Self.ignoreAction {
                if model.cable?.pin == pin { model.cable = nil }
                return
            }
            if action == Self.pairAction, model.cable?.pin == pin { model.pair(pin) }
            self.openConnection()
        }
        completionHandler()
    }
}
