import AppKit
import CoreGraphics
import Foundation
import GestureBridge
import IOKit.hidsystem
import LoginKit
import Observation
import PersonalSetupKit
import UserNotifications

enum Page: String, CaseIterable {
    case connection = "设备连接"
    case layout = "屏幕排列"
    case colorSync = "色温与亮度同步"
    case input = "输入与手势"
    case exchange = "剪贴板与文件"
    case audio = "音频共享"
    case access = "登录与唤醒"
    case permissions = "权限与诊断"
    var icon: String {
        switch self {
        case .connection: "point.3.connected.trianglepath.dotted"
        case .layout: "display.2"
        case .colorSync: "sun.horizon"
        case .input: "hand.point.up.left"
        case .exchange: "doc.on.clipboard"
        case .audio: "waveform"
        case .access: "lock.desktopcomputer"
        case .permissions: "lock.shield"
        }
    }
}

enum AlertPermission: String {
    case unknown = "尚未请求"
    case on = "已允许"
    case off = "已关闭"
}

@MainActor @Observable
final class AppModel {
    let desk: DeskController
    let links: Connections
    let exchange: Sharing
    let audio: AudioSharing
    let colorSync: ColorSyncController
    let brightnessSync: BrightnessSyncController
    let access: AccessCenter
    let boot: BootSupport
    let windows = WindowPresence()
    @ObservationIgnored lazy var controller: any LoginWindowPresenting = LoginWindowController(access: access, windows: windows)
    var page: Page = .connection
    var accessTab: AccessTab = .screen
    var notice: String?
    private(set) var lastInputIssue: (time: Date, reason: String)?
    var cable: NearbyPeer? {
        didSet { if cable == nil && oldValue != nil { clearAlert() } }
    }
    private(set) var alertID: String?
    @ObservationIgnored var onClearAlert: ((String) -> Void)?
    private var savedPair = false
    @ObservationIgnored private var reconnectOnly = false
    private(set) var mode: LinkMode
    private(set) var permissions: Permissions
    private var freshPermissions: Permissions?
    @ObservationIgnored private var permissionReview: Task<Void, Never>?
    @ObservationIgnored var checkFreshPermissions: @MainActor () async -> Permissions? = PermissionProbe.read
    private(set) var reopening = false
    // Only a user action or a new pairing changes the saved switch. The tap
    // and the live session can be suspended independently as often as needed.
    private(set) var inputRequested = false
    private(set) var sharing = false
    @ObservationIgnored private var retryFilterAfter: TimeInterval = 0
    @ObservationIgnored private var filterBackoff: TimeInterval = 0.5
    private var pausedProbe: (state: GestureProbe, intercept: Bool)?
    private var waitingForPeerDesktop = false
    @ObservationIgnored private var lockEdge = LockEdge()
    @ObservationIgnored private var lastLayout: (pin: String, layout: DisplayLayout)?
    private(set) var exchangeChoice = ShareOptions.off
    private(set) var filter: FilterStatus = .idle
    private(set) var notifications: AlertPermission = .unknown
    private(set) var probe = GestureProbe()
    let windowProbe = WindowProbe()
    private(set) var probeSeconds = 0
    private(set) var probeIntercept = false
    private(set) var timestamp: TimeInterval = ProcessInfo.processInfo.systemUptime
    var windowVisible = true
    private(set) var nativeCheck = false
    private(set) var interfaces = LinkProbe(direct: [:], addresses: [:])
    var showLatency: Bool { didSet { defaults.set(showLatency, forKey: "showLatency"); onUpdate?() } }
    var quitOnCommandQ: Bool {
        didSet {
            defaults.set(quitOnCommandQ, forKey: "quitOnCommandQ")
            onQuitShortcutChanged?(quitOnCommandQ)
        }
    }
    @ObservationIgnored var onQuitShortcutChanged: ((Bool) -> Void)?
    var lockAllMacs: Bool {
        didSet { desk.session.lockAllMacs = lockAllMacs; defaults.set(lockAllMacs, forKey: "lockAllMacs") }
    }
    var reverseVerticalScroll: Bool {
        didSet {
            desk.session.reverseVerticalScroll = reverseVerticalScroll
            defaults.set(reverseVerticalScroll, forKey: "reverseVerticalScroll")
        }
    }
    var reverseHorizontalScroll: Bool {
        didSet {
            desk.session.reverseHorizontalScroll = reverseHorizontalScroll
            defaults.set(reverseHorizontalScroll, forKey: "reverseHorizontalScroll")
        }
    }
    var haptics: Bool {
        didSet { desk.session.haptics = haptics; defaults.set(haptics, forKey: "haptic") }
    }
    var resistance: Double {
        didSet { desk.session.resistance = resistance; defaults.set(resistance, forKey: "resistance") }
    }
    var speed: Double {
        didSet { desk.session.speed = speed; defaults.set(speed, forKey: "cursorSpeed") }
    }
    @ObservationIgnored var onUpdate: (() -> Void)?
    @ObservationIgnored var onAlert: ((NearbyPeer, Bool) -> Void)?
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var identity: DeviceIdentity?
    @ObservationIgnored var readIdentity: () throws -> DeviceIdentity = { try LocalVault().identity() }
    @ObservationIgnored private var lastPermissions: TimeInterval = 0
    @ObservationIgnored private var permissionPoll: Task<Void, Never>?
    @ObservationIgnored var periodicPreflight: (@Sendable (TimingMetrics?) async -> Permissions)?
    @ObservationIgnored private var lastUI: TimeInterval = 0
    @ObservationIgnored private var activity: NSObjectProtocol?
    @ObservationIgnored private var suspended = Set<PauseReason>()
    @ObservationIgnored private var lockReported = false
    @ObservationIgnored private var pendingResumeWake: (pin: String, after: TimeInterval, attempts: Int)?
    @ObservationIgnored private var deferredDiscovery = false
    private var discoveryRequested = false
    @ObservationIgnored private var retryDiscoveryAfter: TimeInterval = 0
    @ObservationIgnored private var discoveryBackoff: TimeInterval = 2
    @ObservationIgnored private var lastConsoleCheck: TimeInterval = 0
    @ObservationIgnored private var lastTapCheck: TimeInterval = 0
    @ObservationIgnored private var lastMaintenanceTick: TimeInterval = -.infinity
    @ObservationIgnored private var lastServicesPause: Bool?
    @ObservationIgnored private var cacheSystemChecks = false
    @ObservationIgnored private var cachedConsole: ConsoleState?
    @ObservationIgnored private var cachedSecureInput: Bool?
    private var locked: Bool { access.state != .desktop }
    private let defaults: UserDefaults
    private let device: NativeInputDevice
    private let tap: EventTap
    private let secureInput: () -> Bool
    private let readPermissions: () -> Permissions

    init(defaults: UserDefaults = .standard, connections: Connections? = nil, board: NSPasteboard? = nil,
         eventTap: EventTap? = nil, sessionDevice: (any InputDevice)? = nil,
         readPermissions: (() -> Permissions)? = nil,
         secureInput: @escaping () -> Bool = { DBIsSecureInput() },
         colorSync: ColorSyncController? = nil, brightnessSync: BrightnessSyncController? = nil,
         audioHardware: (any AudioHardware)? = nil) {
        self.defaults = defaults
        savedPair = defaults.bool(forKey: "hasPairedMac")
        self.readPermissions = readPermissions ?? Permissions.current
        periodicPreflight = readPermissions == nil ? Permissions.preflight : nil
        self.secureInput = secureInput
        mode = LinkMode.saved(in: defaults) ?? .auto
        showLatency = defaults.bool(forKey: "showLatency")
        quitOnCommandQ = defaults.bool(forKey: "quitOnCommandQ")
        lockAllMacs = defaults.bool(forKey: "lockAllMacs")
        reverseVerticalScroll = defaults.bool(forKey: "reverseVerticalScroll")
        reverseHorizontalScroll = defaults.bool(forKey: "reverseHorizontalScroll")
        haptics = defaults.bool(forKey: "haptic")
        resistance = max(0, min(60, defaults.object(forKey: "resistance") as? Double ?? 12))
        speed = max(0.5, min(2, defaults.object(forKey: "cursorSpeed") as? Double ?? 1))
        let device = NativeInputDevice()
        self.device = device
        tap = eventTap ?? EventTap(marker: device.marker)
        permissions = self.readPermissions()
        links = connections ?? Connections(name: Host.current().localizedName ?? "我的 Mac")
        audio = AudioSharing(links: links, defaults: defaults, hardware: audioHardware ?? CoreAudioHardware())
        self.colorSync = colorSync ?? ColorSyncController(links: links, defaults: defaults)
        self.brightnessSync = brightnessSync ?? BrightnessSyncController(links: links, defaults: defaults)
        access = AccessCenter(links: links, defaults: defaults)
        boot = BootSupport(links: links)
        desk = DeskController(links: links, device: sessionDevice ?? device, screens: Monitor.current(), defaults: defaults)
        exchange = Sharing(links: links, board: board)
        device.windows = windows
        device.checkPermissions = { [weak links] in
            links?.measure(.permissions, Permissions.current) ?? Permissions.current()
        }
        device.screens = { [weak self] in self?.currentScreens() ?? Monitor.current() }
        device.onActivationRequest = { [weak self] in
            if let self { self.desk.session.activationRequested(now: self.now) }
        }
        desk.session.keepsBrightnessKeys = { [weak self] in self?.brightnessSync.direction == .source }
        access.localControl = { [weak self] in
            guard let self else { return false }
            return !self.sharing && self.desk.session.role == .local && !self.probe.isActive && self.access.login.managing == nil
        }
        desk.session.allowsTakeover = { [weak self] in self?.access.login.managing == nil }
        access.login.setupControl = { [weak self] in
            guard let self, !self.boot.busy else { return nil }
            return self.desktopControl
        }
        access.settingsAllowed = { [weak self] in
            guard let self else { return false }
            return self.desktopControl != nil && !self.access.busy && !self.boot.busy && !self.probe.isActive
        }
        access.login.setupBlocker = { [weak self] action in
            guard let self else { return "应用正在退出。" }
            return self.loginSetupBlocker(action)
        }
        access.login.prepareForSetup = { [weak self] in self?.pauseForLoginSetup() }
        access.login.finishSetup = { [weak self] in self?.finishLoginSetup() }
        boot.allowed = { [weak self] in
            guard let self else { return false }
            return self.canUseTerminal && NSApp.isActive
        }
        boot.control = { [weak self] in self?.desktopControl }
        boot.prepare = { [weak self] in
            guard let self, self.desk.session.role != .receiving else { return }
            self.stopSharing(nil, cause: .restricted)
        }
        exchange.permitted = { [weak self] in
            guard let self, self.access.login.managing == nil else { return false }
            guard !self.locked, !self.secureInputState() else {
                self.inputInterrupted(.secure)
                return false
            }
            return true
        }
        desk.session.haptics = haptics
        desk.session.lockAllMacs = lockAllMacs
        desk.session.reverseVerticalScroll = reverseVerticalScroll
        desk.session.reverseHorizontalScroll = reverseHorizontalScroll
        desk.session.resistance = resistance
        desk.session.speed = speed
        // The session has already released the pointer and held inputs. A failed
        // handoff must not withdraw readiness or change any saved choice.
        desk.session.onProblem = { [weak self] reason in self?.recordInputIssue(reason) }
        desk.session.onDelivered = { [weak self] input in self?.record(input) }
        desk.session.keyboard.allowed = { [weak self] in
            guard let self, self.sharing, !self.locked, !self.access.busy, !self.boot.busy,
                  !self.reopening else { return false }
            return self.tap.isEnabled && self.permissions.ready && !self.secureInputState() &&
                self.keyboardConsoleAllowed()
        }
        device.capsLock.permitted = { [weak self] in
            guard let session = self?.desk.session else { return false }
            return session.canSendCapsPress && session.keyboard.allowed()
        }
        device.capsLock.perform = { [weak self] action in
            guard let self else { return }
            self.desk.session.sendCapsPress(action, now: self.now)
        }
        device.capsLock.warning = { [weak self] message in self?.notice = message }
        tap.consume = { [weak self] frame, point in self?.handle(frame, point) ?? false }
        tap.isDriving = { [weak self] in self?.desk.session.role == .driving }
        tap.escape = { [weak self] in self?.stopAllSharing("已通过 ⌃⌥Esc 停止共享。", cause: .emergency) }
        tap.interrupted = { [weak self] cause in self?.inputInterrupted(cause) }
        links.onCable = { [weak self] peer in
            guard let self, self.links.trusted == nil, self.links.confirmation == nil else { return }
            self.cable = peer
            self.beginAlert(peer, cable: true)
            self.onUpdate?()
        }
        links.onPairingEnded = { [weak self] in
            self?.cable = nil
            self?.clearAlert()
        }
        links.onNewPairing = { [weak self] in
            self?.pendingResumeWake = nil
            self?.rememberPair(true)
            self?.clearEdge()
            self?.saveInputChoice(false)
            self?.waitingForPeerDesktop = false
            self?.brightnessSync.forgetChoice()
            self?.saveExchangeChoice(.off)
            self?.colorSync.forgetChoice()
            self?.audio.forgetChoice()
        }
        links.onTrustRevoked = { [weak self] in
            self?.pendingResumeWake = nil
            self?.rememberPair(false)
            self?.discoveryRequested = false
            self?.deferredDiscovery = false
            self?.clearEdge()
            self?.brightnessSync.forgetChoice()
            self?.colorSync.forgetChoice()
            self?.audio.forgetChoice()
            self?.clearSharingChoices(nil)
        }
        links.onRequest = { [weak self] peer in
            self?.page = .connection
            self?.cable = nil
            self?.beginAlert(peer, cable: false)
            self?.onUpdate?()
        }
        desk.onLink = { [weak self] in
            guard let self else { return }
            self.cable = nil
            if self.links.online != nil {
                self.loadInputChoice()
                self.loadExchangeChoice()
            } else {
                self.exchange.set(.off)
            }
            self.refreshPermissions()
            self.onUpdate?()
        }
        desk.inputAllowed = { [weak self] in
            guard let self, self.sharing, !self.locked, self.canReceiveDuringSetup else { return false }
            if self.secureInputState() && !self.permissions.secure { self.inputInterrupted(.secure) }
            if self.permissions.secure && self.consoleState() != .desktop {
                self.updateConsole()
                return false
            }
            return self.sharing && !self.locked && self.permissions.canReceive &&
                (self.tap.isEnabled || self.permissions.secure)
        }
        loadInputChoice()
        loadExchangeChoice()
        if links.online != nil { refreshPermissions() }
        runNativeCheck()
    }
    private func beginAlert(_ peer: NearbyPeer, cable: Bool) {
        clearAlert()
        alertID = "deskblend." + UUID().uuidString
        onAlert?(peer, cable)
    }

    private func clearAlert() {
        guard let id = alertID else { return }
        alertID = nil
        onClearAlert?(id)
    }

    func currentAlert(_ id: String, pin: String) -> Bool {
        guard !locked, alertID == id, links.online == nil else { return false }
        if let check = links.confirmation { return check.device.pin == pin && now < check.deadline }
        return links.trusted == nil && cable?.pin == pin && links.available.contains { $0 == cable }
    }

    var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    private func consoleState() -> ConsoleState {
        if cacheSystemChecks, let cachedConsole { return cachedConsole }
        let value = access.console()
        if cacheSystemChecks { cachedConsole = value }
        return value
    }

    private func secureInputState() -> Bool {
        if cacheSystemChecks, let cachedSecureInput { return cachedSecureInput }
        let value = secureInput()
        if cacheSystemChecks { cachedSecureInput = value }
        return value
    }

    private func keyboardConsoleAllowed() -> Bool {
        // The desktop loop refreshes access.state on the existing 0.5 second
        // active-console cadence. Reuse it between refreshes, while direct
        // event callbacks retain a live check for an immediate lock boundary.
        if cacheSystemChecks, now - lastConsoleCheck < 0.5 {
            return access.state == .desktop
        }
        return consoleState() == .desktop
    }
    var running: Bool { links.state != .idle || discoveryRequested }
    var waitingForIdentity: Bool { discoveryRequested && identity == nil && links.controllerIdentity == nil }
    var hasPair: Bool { links.trusted != nil || savedPair }
    var startTitle: String { hasPair ? "恢复连接" : "添加 Mac" }
    var networkTitle: String { links.state == .browsing ? "服务运行中" : links.state.rawValue }
    var connectionTitle: String {
        if links.confirmation != nil { return "核对配对码" }
        if let peer = links.online { return "已连接 · " + peer.route.kind.rawValue }
        if waitingForIdentity { return "等待本机身份可用" }
        if links.state == .blocked { return "请允许本地网络访问" }
        if links.state == .failed { return "连接暂不可用" }
        if !running { return hasPair ? "已停止自动连接" : "尚未配对" }
        if links.needsPairing != nil { return "对端已移除配对" }
        if hasPair { return links.dialing ? "正在重新连接" : "等待这台 Mac 上线" }
        return links.available.isEmpty ? "正在查找附近的 Mac" : "选择要配对的 Mac"
    }
    enum LatencyReading: Equatable {
        case unavailable, measuring, measured(Double)

        var text: String {
            switch self {
            case .unavailable: "—"
            case .measuring: "测量中"
            case .measured(let ms): Latency.format(ms) + " ms"
            }
        }
    }
    var latencyReading: LatencyReading {
        if let ms = access.control.roundTripMS { return .measured(ms) }
        guard links.online != nil else { return .unavailable }
        if links.latency.samples.isEmpty { return .measuring }
        if let value = links.latency.current(now: timestamp) { return .measured(value) }
        return .unavailable
    }
    var latencyText: String { latencyReading.text }
    var serviceTitle: String {
        if access.control.active { return "正在受限输入" }
        if access.loginConnected { return "登录窗口已连接" }
        return connectionTitle
    }
    var sessionTitle: String {
        if desk.session.enabled {
            if !desk.session.localCapture && desk.session.role == .local { return "安全输入 · 仅接收" }
            return desk.session.role.rawValue
        }
        if !inputRequested { return "输入共享已关闭" }
        if locked { return "等待本机桌面恢复" }
        if links.online == nil { return "等待对端连接" }
        if access.login.managing != nil { return "管理登录服务期间暂停" }
        if access.busy || waitingForPeerDesktop { return "等待普通桌面恢复" }
        if probeIntercept { return "拦截测试期间暂停" }
        if !permissions.canReceive { return "等待输入权限恢复" }
        if !Monitor.validGroup(desk.screens) { return "等待本机显示器恢复" }
        if filter == .failed { return "正在重试输入过滤器" }
        if !desk.localReady { return "等待本机就绪" }
        return "等待对端就绪"
    }

    func launch() {
        if !links.localTest { audio.recover() }
        updateConsole()
        refreshPermissions()
        refreshNotifications()
        if defaults.bool(forKey: "discoverOnOpen") {
            reconnectOnly = true
            if locked { deferredDiscovery = true } else { startDiscovery() }
        }
        Task { [weak self] in await self?.access.login.refresh() }
        timer = Task { [weak self] in
            while !Task.isCancelled {
                let active = self?.sharing == true || self?.tap.mode != nil || self?.access.busy == true
                let exchanging = self?.exchange.link.ready == true || self?.brightnessSync.direction == .source ||
                    self?.access.wake.watching == true ||
                    self?.lockEdge.pending == true || self?.access.edgeOffer != nil
                try? await Task.sleep(for: .milliseconds(active ? 50 : exchanging ? 110 : 500))
                guard !Task.isCancelled else { break }
                self?.advance()
            }
        }
    }
    func terminate() {
        timer?.cancel()
        permissionPoll?.cancel()
        permissionPoll = nil
        clearPermissionReview()
        colorSync.terminate()
        brightnessSync.terminate()
        audio.terminate()
        pendingResumeWake = nil
        discoveryRequested = false
        inputRequested = false
        stopSharing(nil)
        access.stopLoginSearch()
        links.stop()
        device.restore(to: nil)
    }

    private func rememberPair(_ paired: Bool) {
        savedPair = paired
        reconnectOnly = paired
        defaults.set(paired, forKey: "hasPairedMac")
        defaults.set(paired, forKey: "discoverOnOpen")
    }

    func retryConnection() {
        guard !locked, links.online == nil, links.confirmation == nil else { return }
        if links.state == .browsing { links.retryNow() }
        else { startDiscovery() }
    }

    func startDiscovery() {
        guard !locked else { return }
        if links.online != nil || links.state == .browsing { return }
        reconnectOnly = reconnectOnly || hasPair
        discoveryRequested = true
        discoveryBackoff = 2
        openDiscovery()
    }
    private func openDiscovery() {
        retryDiscoveryAfter = now + discoveryBackoff
        discoveryBackoff = min(30, discoveryBackoff * 2)
        do {
            if identity == nil { identity = try readIdentity() }
            guard let identity else { return }
            notice = nil
            access.stopLoginSearch()
            links.start(identity, mode: mode, reconnectOnly: reconnectOnly)
            guard links.state != .failed else { return }
            rememberPair(links.trusted != nil)
            if links.state == .idle {
                discoveryRequested = false
                return
            }
            loadInputChoice()
            loadExchangeChoice()
            colorSync.loadChoice()
            brightnessSync.loadChoice()
            audio.loadChoice()
        } catch { notice = error.localizedDescription }
    }

    // The transport handles ordinary disconnections. Only restart discovery
    // if startup failed or the network service itself became unavailable.
    private func recoverDiscovery(_ time: TimeInterval) {
        guard discoveryRequested else { return }
        if links.state == .browsing || links.online != nil {
            discoveryBackoff = 2
            return
        }
        guard waitingForIdentity || links.state == .failed || links.state == .blocked,
              time >= retryDiscoveryAfter, !locked, !reopening, links.confirmation == nil,
              !access.busy, !access.loginConnected, !access.login.busy, !boot.busy else { return }
        openDiscovery()
    }
    func stopDiscovery() {
        stopAllSharing()
        pendingResumeWake = nil
        access.wake.reset()
        access.stopLoginSearch()
        deferredDiscovery = false
        discoveryRequested = false
        if links.trusted != nil { savedPair = true; defaults.set(true, forKey: "hasPairedMac") }
        reconnectOnly = hasPair
        defaults.set(false, forKey: "discoverOnOpen")
        links.stop()
        links.error = nil
        cable = nil
    }
    func changeMode(_ mode: LinkMode) {
        guard self.mode != mode else { return }
        self.mode = mode
        defaults.set(mode.rawValue, forKey: LinkMode.preferenceKey)
        access.login.modeDidChange()
        cable = nil
        if links.controllerIdentity != nil { links.changeMode(mode) }
        else if running { startDiscovery() }
    }
    func pair(_ pin: String) {
        guard !locked, links.confirmation == nil, links.online == nil,
              links.needsPairing?.pin == pin || (links.trusted == nil && links.available.contains { $0.pin == pin })
        else { return }
        page = .connection
        cable = nil
        links.request(pin)
    }
    func forget() {
        clearSharingChoices(nil)
        links.forget()
    }

    private func recordInputIssue(_ reason: String) {
        lastInputIssue = (Date(), reason)
        notice = reason
        onUpdate?()
    }

    func currentScreens() -> [Monitor] {
        links.measure(.displays) {
            let screens = Monitor.current()
            return screens.isEmpty ? Monitor.current() : screens
        }
    }

    @discardableResult func pollPermissions() -> Task<Void, Never>? {
        if let permissionPoll { return permissionPoll }
        guard let periodicPreflight else { refreshPermissions(); return nil }
        let metrics = links.activeMetrics
        permissionPoll = Task { [weak self] in
            guard !Task.isCancelled else { return }
            var result = await periodicPreflight(metrics)
            guard !Task.isCancelled, let self else { return }
            permissionPoll = nil
            // A background result can revoke but never grant new access.
            if (!permissions.listen && result.listen) || (!permissions.post && result.post) ||
               (!permissions.targets && result.targets) {
                refreshPermissions()
                return
            }
            result.secure = secureInput()
            applyPermissions(result)
        }
        return permissionPoll
    }

    func refreshPermissions() {
        permissionPoll?.cancel()
        permissionPoll = nil
        applyPermissions(links.measure(.permissions, readPermissions))
    }

    private func applyPermissions(_ new: Permissions) {
        if permissions != new {
            let grantsChanged = new.missing != permissions.missing
            permissions = new
            if grantsChanged {
                if page == .permissions { reviewPermissions() }
                else { clearPermissionReview() }
            }
        }
        lastPermissions = now
        if new.secure && (inputRequested || probe.isActive || exchange.link.local != .off) {
            // The focused lock panel owns Secure Event Input after stopping
            // normal sharing. A permission poll must not cancel its own session.
            if !sharing, new.canReceive, access.control.engaged, access.inForeground() { return }
            inputInterrupted(.secure)
            return
        }
        if !new.secure && !desk.session.localCapture { reconcile() }
        if (sharing && !new.canReceive) || (probe.isActive && (!new.listen || (probeIntercept && !new.ready))) {
            stopSharing(nil, includeExchange: false, cause: .permission)
            recordInputIssue("输入权限暂不可用，生效后自动恢复。")
        } else if (sharing || tap.mode != nil) && !tap.isEnabled {
            inputInterrupted(.disabled)
        } else if inputRequested && (!sharing || !desk.localReady || links.online == nil) {
            reconcile()
        }
        resumeExchangeIfReady()
    }

    // A tap or secure-input notification can beat the workspace lock notification.
    private func inputInterrupted(_ cause: EventTap.Interruption) {
        guard !locked else { return }
        updateConsole()
        guard !locked else { return }
        switch secureInputState() ? .secure : cause {
        case .gesture:
            desk.session.stop(now: now, reason: .gesture)
            recordInputIssue("未能解析手势，已返回本机。可再次跨屏。")
        case .secure:
            // Secure Event Input blocks local capture. A trusted peer can still
            // drive this unlocked desktop. Keep exchange paused as before.
            if !permissions.secure { permissions.secure = true }
            if exchange.link.local != .off { exchange.set(.off) }
            if probe.isActive {
                probe.stop()
                probeSeconds = 0
                probeIntercept = false
            }
            windowProbe.stop()
            cancelEdge()
            reconcile()
        case .disabled, .timeout:
            filterFailed(cause == .timeout ? "系统因超时暂停了输入过滤器" : "输入过滤器已失效",
                         cause: cause == .timeout ? .filterTimeout : .filter)
        }
    }

    private var canReceiveDuringSetup: Bool {
        if !access.busy { return true }
        return !access.receiver.active && !access.control.engaged &&
            access.login.keepsSetupInput && inputRequested
    }

    private func desktopReady(receiving: Bool = false) -> Bool {
        guard !locked, receiving || !secureInputState(), receiving ? canReceiveDuringSetup : !access.busy,
              (!boot.busy || (receiving && desk.session.role == .receiving)), !reopening,
              consoleState() == .desktop else { return false }
        // Closing the restricted window is not evidence of an unlocked peer.
        if waitingForPeerDesktop {
            guard !desk.peerScreens.isEmpty, access.control.offer == nil else { return false }
            waitingForPeerDesktop = false
        }
        return true
    }

    func permissionState(_ key: KeyPath<Permissions, Bool>) -> PermissionState {
        if permissions[keyPath: key] { return .allowed }
        return freshPermissions?[keyPath: key] == true ? .needsReopen : .missing
    }

    func clearPermissionReview() {
        permissionReview?.cancel()
        permissionReview = nil
        freshPermissions = nil
    }

    func reviewPermissions() {
        clearPermissionReview()
        guard !permissions.missing.isEmpty, !reopening else { return }
        permissionReview = Task { [weak self, checkFreshPermissions] in
            // Coalesce activation and appearance when opening the window.
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            let result = await checkFreshPermissions()
            guard !Task.isCancelled else { return }
            self?.freshPermissions = result
        }
    }

    func refreshDiagnostics() {
        refreshPermissions()
        reviewPermissions()
        refreshNotifications()
        interfaces = LinkProbe.snapshot()
        runNativeCheck()
        desk.updateScreens(currentScreens())
    }

    var reopenBlocker: String? {
        if links.confirmation != nil { return "请先完成或取消配对。" }
        if exchange.transferringFiles { return "请等待文件传输完成。" }
        if exchange.clipboard.transferring { return "请等待剪贴板同步完成。" }
        if exchange.files.cleanup.pending { return "请等待临时文件清理完成。" }
        if probe.isActive || windowProbe.active || access.busy {
            return "请先停止受限输入或手势检测。"
        }
        if locked || boot.busy || access.login.busy { return "请在本机解锁且登录与唤醒操作结束后再试。" }
        if desktopControl == nil { return "请在要重开的桌面上确认操作。" }
        return nil
    }

    func reopenForPermissions(
        open: @MainActor (URL, NSWorkspace.OpenConfiguration) async throws -> pid_t = DeskBlendApp.openInstance,
        quit: () -> Void = { NSApp.terminate(nil) }
    ) async {
        guard !reopening else { return }
        if let reason = reopenBlocker { notice = reason; return }
        reopening = true
        // Release the old listener before another copy advertises our identity.
        // stopDiscovery() would also clear the user's launch preference.
        let previous = links.controllerIdentity
        access.stopLoginSearch()
        // Suspend the live channel without changing the paired Mac's saved options.
        exchange.set(.off)
        links.stop()
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        config.arguments = [DeskBlendApp.permissionsArgument]
        do {
            let pid = try await open(Bundle.main.bundleURL, config)
            guard pid > 0, pid != getpid() else { throw CocoaError(.executableNotLoadable) }
            quit()
        } catch {
            reopening = false
            if let previous { links.start(previous, mode: links.mode) }
            notice = "无法自动重开。请从菜单栏选择「退出 DeskBlend」，再从原位置打开。"
        }
    }

    func refreshNotifications() {
        guard Bundle.main.bundleIdentifier == "local.deskblend.DeskBlend" else { return }
        Task {
            let settings = await UNUserNotificationCenter.current().notificationSettings()
            switch settings.authorizationStatus {
            case .authorized, .provisional: notifications = .on
            case .denied: notifications = .off
            default: notifications = .unknown
            }
        }
    }
    func askNotifications() {
        Task {
            do {
                _ = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert])
                refreshNotifications()
            } catch { notice = "系统未能开启通知，请在系统设置中允许 DeskBlend 提醒。" }
        }
    }
    func runNativeCheck() {
        let sample = GestureFrame(type: 30, subtype: 23, phase: 2, fields: [123: 1, 124: 0.5])
        guard let event = GestureAdapter.rebuild(sample, at: .zero),
              let hid = GestureAdapter.capture(event)?.hid else { nativeCheck = false; return }
        nativeCheck = hid.kind == 23 && hid.phase == 2 && hid.values[2] == 0.5
    }

    // Only preferences live here. The Keychain pairing and the authenticated
    // live connection still establish the identity of the other Mac.
    private var inputKey: String? { links.localPin.map { "input.v1." + $0 } }

    private func loadInputChoice() {
        guard let key = inputKey, let peer = links.trusted?.pin else {
            inputRequested = false
            return
        }
        // Pre-upgrade pairs had no saved switch. New confirmations always
        // write an explicit off, including re-pairing with the same keys.
        if defaults.object(forKey: key) == nil {
            saveInputChoice(true)
            return
        }
        let saved = defaults.dictionary(forKey: key)
        inputRequested = saved?["peer"] as? String == peer && saved?["enabled"] as? Bool == true
    }

    private func saveInputChoice(_ enabled: Bool) {
        inputRequested = enabled
        retryFilterAfter = 0
        filterBackoff = 0.5
        guard let key = inputKey else { return }
        guard let peer = links.trusted?.pin else {
            // During a failed Keychain read, absence would count as an upgrade
            // on retry. Remember an explicit stop even while trust is unreadable.
            if links.state == .failed { defaults.set(["enabled": false], forKey: key) }
            else { defaults.removeObject(forKey: key) }
            return
        }
        defaults.set(["peer": peer, "enabled": enabled], forKey: key)
    }

    private var exchangeKey: String? { links.localPin.map { "exchange.v1." + $0 } }

    private func loadExchangeChoice() {
        guard let key = exchangeKey, let peer = links.trusted?.pin,
              let saved = defaults.dictionary(forKey: key), saved["peer"] as? String == peer,
              let clipboard = saved["clipboard"] as? Bool, let files = saved["files"] as? Bool else {
            exchangeChoice = .off
            return
        }
        exchangeChoice = .init(clipboard: clipboard, files: files)
    }

    private func saveExchangeChoice(_ options: ShareOptions) {
        exchangeChoice = options
        guard let key = exchangeKey else { return }
        guard options != .off, let peer = links.trusted?.pin else {
            defaults.removeObject(forKey: key)
            return
        }
        defaults.set(["peer": peer, "clipboard": options.clipboard, "files": options.files], forKey: key)
    }

    private func resumeExchangeIfReady() {
        guard exchangeChoice != .off, exchange.link.local != exchangeChoice,
              links.supportsExchange, links.online?.pin == links.trusted?.pin, desktopReady() else { return }
        exchange.set(exchangeChoice)
        onUpdate?()
    }

    func setExchange(_ options: ShareOptions) {
        let available = links.supportsExchange && desktopReady()
        let adding = options.common(with: exchangeChoice) != options
        if adding {
            guard access.login.managing == nil else { return }
            guard links.supportsExchange else {
                notice = "请先连接另一台运行新版 DeskBlend 的 Mac。"
                return
            }
            guard available else {
                notice = "请先解锁设备并结束受限输入或安全输入。"
                return
            }
        }
        saveExchangeChoice(options)
        notice = nil
        exchange.set(available ? options : .off)
        onUpdate?()
    }

    func setSharing(_ value: Bool) {
        if !value {
            saveInputChoice(false)
            if sharing { stopSharing(nil, includeExchange: false) }
            if filter == .failed { filter = .idle }
            if notice == lastInputIssue?.reason { notice = nil }
            onUpdate?()
            return
        }
        guard access.login.managing == nil else { return }
        refreshPermissions()
        guard !locked, !access.busy else {
            notice = locked ? "请先解锁本机。" : "请先停止受限输入。"
            return
        }
        guard links.trusted != nil else {
            if !permissions.ready { notice = nil; page = .permissions; return }
            page = .connection
            notice = "请先连接并确认另一台 Mac。"
            return
        }
        if probe.isActive { stopProbe() }
        notice = nil
        saveInputChoice(true)
        if !running { startDiscovery() }
        if !permissions.missing.isEmpty { page = .permissions }
        reconcile()
    }
    func stopAllSharing(_ reason: String? = nil, cause: ControlEnd = .stopped) {
        if access.edgeLockEnabled { setEdgeLock(.off) }
        colorSync.disable()
        brightnessSync.disable()
        audio.disable()
        clearSharingChoices(reason, cause: cause)
    }

    // Reserved for a deliberate stop or loss of trust. Runtime interruptions
    // release only the affected live session and keep the switches intact.
    private func clearSharingChoices(_ reason: String?, cause: ControlEnd = .stopped) {
        saveInputChoice(false)
        waitingForPeerDesktop = false
        saveExchangeChoice(.off)
        stopSharing(reason, cause: cause)
    }

    private func stopSharing(_ reason: String?, includeExchange: Bool = true, forSetup: Bool = false,
                             cause: ControlEnd = .stopped) {
        // Preserve the initiating cause before readiness changes can end the same session.
        desk.session.stop(now: now, reason: cause)
        cancelEdge()
        access.cancel()
        if includeExchange { exchange.set(.off) }
        sharing = false
        if forSetup { windowProbe.pause() } else { windowProbe.stop() }
        pausedProbe = forSetup && probe.isActive ? (probe, probeIntercept) : nil
        probe.stop()
        probeSeconds = 0
        probeIntercept = false
        desk.setReady(false)
        tap.stop()
        filter = .idle
        if let activity { ProcessInfo.processInfo.endActivity(activity); self.activity = nil }
        notice = reason
        onUpdate?()
    }

    enum PauseReason { case sleep, display, inactive }
    func suspend(_ reason: PauseReason = .sleep) {
        if reason != .inactive { pendingResumeWake = nil }
        suspended.insert(reason)
        updateConsole()
        updateDisplaySleep()
    }
    func resume(_ reason: PauseReason = .sleep) {
        // Workspace sends independent display and system notifications in
        // either order. Only the last matching wake starts the recovery clock.
        let removed = suspended.remove(reason) != nil
        let awake = !suspended.contains(.sleep) && !suspended.contains(.display)
        let didWake = removed && reason != .inactive && awake
        if didWake { brightnessSync.didWake() }
        if suspended.isEmpty { desk.updateScreens(currentScreens()) }
        updateConsole()
        updateDisplaySleep()
        if suspended.isEmpty { refreshPermissions() }
        if didWake, access.wake.resumeWake != .off, let pin = links.trusted?.pin {
            pendingResumeWake = (pin, now + 0.75, 0)
        }
    }
    private func updateDisplaySleep() {
        access.wake.displaySleep(!suspended.contains(.inactive) && !suspended.isEmpty)
    }
    func reportedLock(_ locked: Bool) {
        lockReported = locked
        updateConsole()
    }
    func updateConsole() {
        lastConsoleCheck = now
        let console = consoleState()
        var state = suspended.isEmpty ? console : .unavailable
        if lockReported && state == .desktop { state = .unavailable }
        guard access.state != state else { return }
        lockEdge.reset()
        stopSharing(nil, cause: .locked)
        cable = nil
        access.setConsole(state)
        suspendDesktopServices(state != .desktop || access.busy || boot.preparingTerminal)
        if state == .desktop && (inputRequested || exchangeChoice != .off) { refreshPermissions() }
        if state == .desktop && deferredDiscovery {
            deferredDiscovery = false
            startDiscovery()
            Task { [weak self] in await self?.access.login.refresh() }
        }
    }

    var canUseTerminal: Bool {
        desktopControl != nil && !access.busy && !probe.isActive &&
        !exchange.transferringFiles && !exchange.clipboard.transferring && !secureInputState()
    }

    var desktopControl: SetupControl? {
        guard !locked, consoleState() == .desktop, !reopening,
              !access.receiver.active, !access.control.engaged else { return nil }
        if desk.session.role == .local { return .local }
        guard desk.session.role == .receiving, sharing, inputRequested, permissions.canReceive,
              desk.localReady, let id = desk.session.receptionID, links.supportsAccess,
              let pin = links.trusted?.pin, links.online?.pin == pin else { return nil }
        return .remote(id, pin, links.mode)
    }

    func confirmControl(_ source: SetupControl?) -> Bool {
        guard let source, desktopControl == source else {
            notice = "控制会话已变化，请重新确认。"
            return false
        }
        return true
    }

    private func loginSetupBlocker(_ action: PersonalAction) -> String? {
        if locked || consoleState() != .desktop { return "请先解锁本机。" }
        if access.busy { return "请先结束受限输入或等待登录服务操作完成。" }
        if exchange.transferringFiles { return "请等整批文件传完，或在「剪贴板与文件」取消传输。" }
        if boot.busy || reopening { return "请等待其他授权操作或应用重开结束。" }
        if desktopControl == nil { return "请在此桌面操作，或由已配对的 Mac 接管此桌面。" }
        if permissions.secure || secureInputState() { return "请先离开密码输入框或结束安全输入。" }
        return nil
    }

    private func pauseForLoginSetup() {
        suspendDesktopServices(true)
        guard access.login.keepsSetupInput else { stopSharing(nil, forSetup: true, cause: .restricted); return }
        // Keep only the paired desktop path alive, including heartbeat and escape.
        cancelEdge()
        exchange.set(.off)
        windowProbe.pause()
        pausedProbe = probe.isActive ? (probe, probeIntercept) : nil
        probe.stop()
        probeSeconds = 0
        probeIntercept = false
        onUpdate?()
    }

    private func finishLoginSetup() {
        let previous = pausedProbe
        pausedProbe = nil
        suspendDesktopServices(locked || access.busy || boot.preparingTerminal || reopening)
        refreshPermissions()
        guard desktopReady(), !permissions.secure else { windowProbe.stop(); return }
        windowProbe.resume(now: now)
        // A diagnostic may only run for the remainder of its original 20 seconds.
        guard let previous, let deadline = previous.state.until, deadline > now,
              permissions.listen, !previous.intercept || permissions.ready else { return }
        probe = previous.state
        probeIntercept = previous.intercept
        probeSeconds = Int(ceil(deadline - now))
        reconcile()
    }

    func wakePeer() {
        guard !locked, !secureInputState(), !access.busy else { return }
        access.wake.request(now: now)
        onUpdate?()
    }
    func autoWake(_ on: Bool) {
        lockEdge.reset()
        if access.wake.setAutomatic(on), on, let layout = desk.layout {
            access.wake.remember(layout, now: now)
        }
    }
    func autoResumeWake(_ mode: ResumeWakeMode) {
        guard access.wake.setResumeWake(mode) else {
            notice = links.error ?? "无法保存唤醒联动设置。"
            onUpdate?()
            return
        }
        pendingResumeWake = nil
        onUpdate?()
    }
    private func clearEdge() {
        lastLayout = nil
        lockEdge.reset()
    }

    private func processResumeWake(_ time: TimeInterval) {
        guard let pending = pendingResumeWake, time >= pending.after else { return }
        let wake = access.wake
        guard wake.resumeWake != .off, links.trusted?.pin == pending.pin,
              wake.status != .waiting, !wake.loginConnected else { pendingResumeWake = nil; return }
        guard !locked, consoleState() == .desktop, !secureInputState(), !access.busy,
              !boot.busy, !reopening else { return }
        wake.request(now: time, onResume: true)
        pendingResumeWake = nil
        // Allow the cable and the peer's display report to recover after sleep.
        // Failed LAN sends use the coordinator's longer broadcast cooldown.
        if wake.status != .waiting, pending.attempts < 2 {
            let delay: TimeInterval = wake.status == .noRoute || wake.status == .failed ? 10 : 2
            pendingResumeWake = (pending.pin, time + delay, pending.attempts + 1)
        }
    }

    func setEdgeLock(_ mode: LockEntryMode) {
        cancelEdge()
        if !access.setEdgeLock(mode) { notice = links.error ?? "无法保存锁屏滑入设置。" }
        onUpdate?()
    }

    private func trackWake(_ time: TimeInterval) {
        guard !links.localTest else { return }
        trackEdge(time, sample: {
            guard NSEvent.pressedMouseButtons == 0,
                  let front = NSWorkspace.shared.frontmostApplication?.processIdentifier,
                  let point = CGEvent(source: nil)?.location else { return nil }
            let activity = [CGEventType.keyDown, .flagsChanged, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel]
                .reduce(UInt64(0)) { $0 + UInt64(CGEventSource.counterForEventType(.hidSystemState, eventType: $1)) }
            return (point, front, activity)
        }, keysUp: {
            !(0..<128).contains { $0 != 57 && CGEventSource.keyState(.hidSystemState, key: CGKeyCode($0)) }
        })
    }

    func trackEdge(_ time: TimeInterval, sample: () -> (point: CGPoint, front: pid_t, activity: UInt64)?,
                   keysUp: () -> Bool) {
        let wake = access.wake
        let enabled = access.edgeLockEnabled
        guard wake.automatic || enabled, let pin = links.trusted?.pin else {
            clearEdge()
            return
        }
        // Locking both Macs invalidates the live desktop layout. Keep the
        // known seam for this pair, never the approach or its authorization.
        guard !locked, !desk.session.displayChangePending else { lockEdge.reset(); return }
        if let lastLayout, lastLayout.pin != pin || lastLayout.layout.local != desk.screens { clearEdge() }
        if let layout = desk.layout {
            lastLayout = (pin, layout)
            if wake.automatic { wake.remember(layout, now: time) }
        }
        let offer = access.edgeOffer
        let waiting = lockEdge.pending && wake.automatic && (links.online == nil || access.allowsEdgeRoute) &&
            (wake.status == .waiting || wake.status == .connected)
        if lockEdge.pending && (!waiting || (wake.status == .connected && desk.peerReady && offer == nil)) {
            lockEdge.reset()
            return
        }
        guard wake.watching || waiting || offer != nil, !controller.isPresented,
              !wake.loginConnected, !access.busy, !boot.busy, !reopening, !probe.isActive, !windowProbe.active,
              !exchange.transferringFiles, !exchange.clipboard.transferring, desk.session.role == .local,
              let layout = lastLayout?.layout ?? wake.savedLayout, layout.local == desk.screens,
              !secureInputState(), consoleState() == .desktop, let input = sample() else { lockEdge.reset(); return }
        let context = LockEdge.Context(pin: pin, layout: layout, application: input.front, activity: input.activity)
        switch lockEdge.sample(input.point, context: context, offer: offer, wake: wake.watching, now: time,
                               progress: wake.status) {
        case .wake:
            wake.request(now: time)
            if !enabled || wake.status != .waiting || (links.online != nil && !access.allowsEdgeRoute) {
                lockEdge.reset()
            }
        case .enter(let hit):
            guard offer != nil, !wake.peerDisplaySleeping, permissions.canReceive, keysUp() else { return }
            guard let pointer = LockPointer(entry: hit, layout: layout, resistance: resistance),
                  let peer = prepareController() else { return }
            controller.showEdge(peer: peer, pointer: pointer)
        case nil: break
        }
    }

    func showController() {
        if let peer = prepareController() { controller.show(peer: peer) }
    }

    func cancelEdge() {
        lockEdge.reset()
        controller.stopEdge()
    }

    func prepareController() -> TrustedPeer? {
        guard access.login.managing == nil, !locked, !secureInputState(), desk.session.role == .local, access.control.offer != nil,
              let peer = links.trusted, consoleState() == .desktop else {
            notice = "请确认本机已解锁，并等待对端允许受限输入。"
            return nil
        }
        waitingForPeerDesktop = inputRequested || exchangeChoice != .off
        stopSharing(nil, cause: .restricted)
        if waitingForPeerDesktop { desk.invalidatePeerDesktop() }
        return peer
    }

    func startProbe(intercept: Bool) {
        refreshPermissions()
        guard !locked, !access.busy, permissions.listen, !permissions.secure, !intercept || permissions.ready else {
            page = .permissions
            notice = "请先允许所需的输入权限。"
            return
        }
        if intercept && sharing { stopSharing(nil, includeExchange: false, cause: .restricted) }
        probeIntercept = intercept
        probe.start(now: now)
        probeSeconds = 20
        reconcile()
    }
    func stopProbe() {
        pausedProbe = nil
        probe.stop()
        probeSeconds = 0
        probeIntercept = false
        reconcile()
    }

    private func filterFailed(_ reason: String, cause: ControlEnd = .filter) {
        stopSharing(nil, includeExchange: false, cause: cause)
        filter = .failed
        if inputRequested {
            retryFilterAfter = now + filterBackoff
            filterBackoff = min(8, filterBackoff * 2)
        }
        recordInputIssue(reason + (inputRequested ? "，输入共享开关保持开启。" : "，请检查权限。"))
    }

    private func reconcile() {
        let wantsShare = inputRequested && !probeIntercept && permissions.canReceive &&
            links.online != nil && links.online?.pin == links.trusted?.pin &&
            Monitor.validGroup(desk.screens) && desktopReady(receiving: true)
        let capture = !permissions.secure && !secureInputState()
        desk.session.setLocalCapture(capture, now: now)
        let active = (wantsShare || probeIntercept) && capture
        let mode: EventTap.Mode = active ? .share : .probe
        if wantsShare && capture && !sharing && now < retryFilterAfter { return }
        if !wantsShare && !active && !probe.isActive && !sharing && tap.mode == nil && !desk.localReady { return }
        if wantsShare || active || probe.isActive {
            if !capture {
                if tap.mode != nil { tap.stop() }
            } else if !(tap.mode == mode && tap.isEnabled) && !tap.start(mode) {
                filterFailed("暂时无法启用输入过滤器")
                return
            }
            if wantsShare {
                retryFilterAfter = 0
                filterBackoff = 0.5
                if !sharing && notice == lastInputIssue?.reason { notice = nil }
            }
            if activity == nil {
                activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep,
                                                                reason: "DeskBlend 输入共享")
            }
            filter = active ? .running : .idle
        } else {
            tap.stop()
            filter = .idle
            if let activity { ProcessInfo.processInfo.endActivity(activity); self.activity = nil }
        }
        sharing = wantsShare
        desk.setReady(wantsShare)
        onUpdate?()
    }

    private func record(_ frame: InputFrame) {
        // Both physical and delivered media keys pass here. Leave routing
        // and key ownership to InputSession and sample the resulting level.
        if case .media(let code, true, let repeated) = frame.action,
           code == UInt16(NX_KEYTYPE_BRIGHTNESS_UP) || code == UInt16(NX_KEYTYPE_BRIGHTNESS_DOWN) {
            brightnessSync.brightnessKeyPressed(repeated: repeated)
        }
        guard probe.isActive else { return }
        switch frame.action {
        case .move(_, .some, _): probe.mark(.drag)
        case .button: probe.mark(.click)
        case .wheel: probe.mark(.scroll)
        case .gesture(let g): probe.record(g)
        default: break
        }
    }
    private func handle(_ frame: InputFrame, _ point: CGPoint) -> Bool {
        record(frame)
        if probeIntercept {
            if case .gesture = frame.action { return true }
            if case .wheel = frame.action { return true }
            return false
        }
        return desk.session.local(frame, at: point, now: now, captured: tap.capturedAt)
    }

    private func suspendDesktopServices(_ pause: Bool) {
        guard lastServicesPause != pause else { return }
        lastServicesPause = pause
        colorSync.suspend(pause)
        brightnessSync.suspend(pause)
        audio.suspend(pause)
    }

    private func advance() {
        let time = now
        let active = sharing || tap.mode != nil || access.busy
        let exchanging = exchange.link.ready || brightnessSync.direction == .source ||
            access.wake.watching || lockEdge.pending ||
            access.edgeOffer != nil
        cacheSystemChecks = true
        cachedConsole = nil
        cachedSecureInput = nil
        if time - lastConsoleCheck >= (active || exchanging ? 0.5 : 1.0) { updateConsole() }
        access.beginTick(console: access.state)
        defer {
            access.endTick()
            cacheSystemChecks = false
            cachedConsole = nil
            cachedSecureInput = nil
        }
        let maintenanceDue = time - lastMaintenanceTick >= 0.1
        if maintenanceDue {
            lastMaintenanceTick = time
            access.tick()
        }
        let secure = (tap.mode != nil || exchange.link.local != .off) && secureInputState()
        if secure { inputInterrupted(.secure) }
        if time - lastPermissions >= (inputRequested && !locked ? 1.0 : (active || exchanging ? 2.0 : 3.0)) {
            // A wake notification can be the last one even if NSScreen was
            // still empty when it arrived. Resample only while unavailable.
            if inputRequested && !locked && !Monitor.validGroup(desk.screens) {
                desk.updateScreens(currentScreens())
            }
            pollPermissions()
        }
        if tap.mode != nil && time - lastTapCheck >= 1.0 {
            lastTapCheck = time
            if !tap.refreshEnabled() { inputInterrupted(.disabled) }
        }
        // Always check console, secure input and the filter first. A slow
        // clipboard owner or display operation must not delay a due pulse.
        desk.tick(now: now)
        suspendDesktopServices(locked || access.busy || boot.preparingTerminal || reopening)
        if maintenanceDue {
            processResumeWake(time)
            colorSync.tick(now: time)
            brightnessSync.tick(now: time)
            windowProbe.advance(now: time)
        }
        trackWake(time)
        if !secure && !locked && exchange.link.local != .off { exchange.tick(now: time) }
        if probe.isActive {
            probe.advance(now: time, allowed: permissions.listen && !permissions.secure)
            if let until = probe.until {
                let seconds = Int(ceil(until - time))
                if seconds != probeSeconds { probeSeconds = seconds }
            } else { stopProbe() }
        }
        if time - lastUI > 0.5 {
            recoverDiscovery(time)
            if let issue = lastInputIssue, notice == issue.reason,
               desk.session.role == .driving || desk.session.role == .receiving { notice = nil }
            if let cable, !links.available.contains(cable) { self.cable = nil }
            timestamp = time
            lastUI = time
            onUpdate?()
        }
    }
}
