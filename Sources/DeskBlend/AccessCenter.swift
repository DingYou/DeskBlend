import Foundation
import LoginKit
import Observation

enum LockEntryMode: String, Codable, Sendable {
    case off, direct, all

    init(from decoder: any Decoder) throws {
        let field = try decoder.singleValueContainer()
        self = (try? field.decode(String.self)).flatMap(Self.init(rawValue:)) ?? .off
    }
}

/// Stored inside the existing per-peer Keychain record. Legacy pairs have no grants.
struct AccessGrant: Codable, Equatable, Sendable {
    var lock = false
    var shareWake: Bool?
    var remoteWake: WakeLease?
    var edgeWake: Bool?
    var resumeWake: ResumeWakeMode?
    // Keep the old Boolean readable. A new key also lets older apps decode
    // the rest of the pairing without enabling unrestricted edge entry.
    var edgeLock: Bool?
    var edgeLockMode: LockEntryMode?
    var wakeLayout: DisplayLayout?
    var serverPin: String?
    var localLoginID: UUID?
    var bootContact: BootContact?

    var lockEntry: LockEntryMode {
        edgeLockMode ?? (edgeLock == true ? .direct : .off)
    }
}

enum AccessSignal: Codable, Equatable, Sendable {
    case query
    case machine(String?)
    case wake([WakeCard])
    case displaySleeping(Bool)
    case requestDisplay
    case displayFailed
    case entry(LoginMessage)
}

@MainActor @Observable
final class AccessCenter {
    let links: Connections
    let wake: WakeCoordinator
    let login: LoginManagement
    private(set) var loginConnected = false
    @ObservationIgnored private var channel: LoginTransport?
    @ObservationIgnored private var searchAfter: TimeInterval = 0
    @ObservationIgnored var loopbackPort: UInt16?
    let receiver = LoginReceiver()
    let control = LoginControl()
    private(set) var state: ConsoleState = .desktop
    @ObservationIgnored var console: () -> ConsoleState = { ConsoleState.current() }
    @ObservationIgnored var canPost: () -> Bool = { LoginDevice.permitted() }
    @ObservationIgnored var inForeground: () -> Bool = { false }
    @ObservationIgnored var localControl: () -> Bool = { true }
    @ObservationIgnored var settingsAllowed: () -> Bool = { false }
    private let defaults: UserDefaults?
    private let blockedKey = "lockGrant.suspended"
    private var blocked: Bool
    private var edgeBlocked: Bool
    private let edgeBlockedKey = "edgeLock.suspended"
    @ObservationIgnored private var lastCheck: TimeInterval = 0
    @ObservationIgnored private var tickConsole: ConsoleState?

    init(links: Connections, defaults: UserDefaults? = nil) {
        self.links = links
        self.defaults = defaults
        blocked = defaults?.bool(forKey: "lockGrant.suspended") == true
        edgeBlocked = defaults?.bool(forKey: "edgeLock.suspended") == true
        login = LoginManagement(links: links, defaults: defaults)
        wake = WakeCoordinator(links: links, defaults: defaults)
        wake.permitted = { [weak self] in self?.state == .desktop && self?.currentConsole() == .desktop }
        login.permitted = wake.permitted
        settingsAllowed = { [weak self] in self?.localControl() == true }
        login.settingsAllowed = { [weak self] in self?.settingsAllowed() == true }
        wake.settingsAllowed = login.settingsAllowed
        login.changed = { [weak self] in self?.stopLoginSearch() }
        LoginDevice().attach(to: receiver)
        receiver.allowed = { [weak self] in
            guard let self, self.login.managing == nil, self.state == .locked, self.lockEnabled, !self.blocked,
                  self.links.supportsAccess, self.currentConsole() == .locked, self.canPost() else { return nil }
            return .locked
        }
        receiver.send = { [weak links] in links?.publish(.access(.entry($0))) }
        control.send = { [weak self] message in
            guard let self else { return }
            if self.loginConnected { self.channel?.send(message) }
            else { self.links.publish(.access(.entry(message))) }
        }
        control.focused = { [weak self] in
            guard let self else { return false }
            return self.state == .desktop && self.inForeground() && self.localControl() &&
                   self.currentConsole() == .desktop &&
                   (self.links.supportsAccess || self.loginConnected)
        }
        links.onRetireLogin = { [weak self] hadGrant in self?.forget(hadGrant: hadGrant) }
        links.onAccessRoute = { [weak self] in self?.route($0) }
        links.onAccessSignal = { [weak self] in self?.receive($0) }
    }

    var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    /// Reuse the AppModel console snapshot for all checks made during one
    /// desktop tick. Event-driven calls outside that tick still read live state.
    func beginTick(console: ConsoleState) { tickConsole = console }
    func endTick() { tickConsole = nil }
    private func currentConsole() -> ConsoleState { tickConsole ?? console() }
    var busy: Bool { receiver.active || control.engaged || login.managing != nil }
    var lockEnabled: Bool { links.trusted?.access?.lock == true && !blocked }
    var edgeLockMode: LockEntryMode { edgeBlocked ? .off : links.trusted?.access?.lockEntry ?? .off }
    var edgeLockEnabled: Bool { edgeLockMode != .off }

    /// Only the authenticated socket carrying this offer counts. A wake
    /// request can use a previous interface, but input must never follow it.
    var allowsEdgeRoute: Bool {
        guard links.supportsAccess, let peer = links.online else { return false }
        switch edgeLockMode {
        case .off: return false
        case .direct: return peer.route.kind.isDirect
        case .all: return true
        }
    }
    var edgeOffer: LoginOffer? {
        guard let offer = control.offer, offer.surface == .locked, allowsEdgeRoute else { return nil }
        return offer
    }

    @discardableResult
    func setEdgeLock(_ value: LockEntryMode) -> Bool {
        if value != .off {
            guard state == .desktop, currentConsole() == .desktop, links.supportsAccess, !busy else { return false }
        }
        if value == .off || (value == .direct && edgeLockMode == .all) {
            // A failed write must not silently restore sliding over Wi-Fi.
            edgeBlocked = true
            defaults?.set(true, forKey: edgeBlockedKey)
        }
        guard links.updateAccess({ $0.edgeLock = nil; $0.edgeLockMode = value }) else { return false }
        edgeBlocked = false
        defaults?.removeObject(forKey: edgeBlockedKey)
        return true
    }

    @discardableResult
    func setLockGrant(_ enabled: Bool) -> Bool {
        guard state == .desktop, currentConsole() == .desktop, links.trusted != nil,
              !enabled || (links.supportsAccess && settingsAllowed() && canPost()) else { return false }
        if !enabled {
            blocked = true
            defaults?.set(true, forKey: blockedKey)
            receiver.cancel()
        }
        guard links.updateAccess({ $0.lock = enabled }) else { return false }
        blocked = false
        defaults?.removeObject(forKey: blockedKey)
        return true
    }

    func setConsole(_ value: ConsoleState) {
        guard state != value else { return }
        cancel()
        control.reset()
        stopLoginSearch()
        state = value
        if tickConsole != nil { tickConsole = value }
        if value != .desktop { login.invalidateUpgrade() }
        wake.reset(keepRoute: true)
        links.desktopAllowed = value == .desktop
        if links.supportsAccess { announce() }
    }
    func cancel() {
        control.cancel()
        receiver.cancel()
    }
    private func forget(hadGrant: Bool) {
        cancel()
        control.reset()
        stopLoginSearch()
        login.forget(hadGrant: hadGrant)
        wake.forget()
        edgeBlocked = false
        defaults?.removeObject(forKey: edgeBlockedKey)
        blocked = false
        defaults?.removeObject(forKey: blockedKey)
    }
    private func route(_ available: Bool) {
        stopLoginSearch()
        receiver.reset()
        control.reset()
        if links.online != nil { wake.connected() }
        if available {
            login.reconcileEnrollment()
            announce()
        }
    }
    private func announce() {
        receiver.announce(now: now)
        wake.announce()
        login.announce()
        if state == .desktop {
            links.publish(.access(.query))
        }
    }
    private func receive(_ signal: AccessSignal) {
        guard links.supportsAccess else { return }
        switch signal {
        case .query:
            receiver.announce(now: now)
            wake.announce()
            login.announce()
        case .machine(let pin): login.receive(pin)
        case .wake(let cards): wake.receive(cards)
        case .displaySleeping(let sleeping): wake.peerDisplay(sleeping, now: now)
        case .requestDisplay: wake.receiveDisplayRequest(now: now)
        case .displayFailed: wake.displayFailed()
        case .entry(let message):
            if state == .locked && message.toReceiver {
                receiver.receive(message, now: now)
            } else if state == .desktop {
                if case .offer(let offer?) = message, offer.surface != .locked { return }
                control.receive(message, now: now)
            }
        }
    }
    func stopLoginSearch() {
        guard let channel else { return }
        self.channel = nil
        loginConnected = false
        wake.loginConnected = false
        control.reset()
        channel.stop()
    }

    private func searchForLoginWindow(now: TimeInterval) {
        guard state == .desktop, links.online == nil, links.state == .browsing,
              let pin = login.remotePin, let identity = links.controllerIdentity,
              !links.localTest || loopbackPort != nil else { stopLoginSearch(); return }
        guard channel == nil, now >= searchAfter, currentConsole() == .desktop else { return }
        let channel = LoginTransport(identity: identity, pin: pin, mode: links.mode, server: false,
                                     localTest: links.localTest)
        self.channel = channel
        channel.changed = { [weak self, weak channel] connected in
            guard let self, let channel, self.channel === channel else { return }
            self.control.reset()
            self.loginConnected = connected
            self.wake.loginConnected = connected
            if connected { self.wake.connected() }
        }
        channel.message = { [weak self, weak channel] message in
            guard let self, let channel, self.channel === channel, self.loginConnected,
                  self.login.remotePin == pin, self.links.online == nil, self.state == .desktop else { return }
            if case .offer(let offer?) = message, offer.surface != .loginWindow { return }
            self.control.receive(message, now: self.now)
        }
        channel.failed = { [weak self, weak channel] in
            guard let self, let channel, self.channel === channel else { return }
            self.searchAfter = self.now + 10
            self.stopLoginSearch()
        }
        channel.start(testPort: loopbackPort)
    }

    func tick() {
        let time = now
        searchForLoginWindow(now: time)
        if receiver.active || (state == .locked && time - lastCheck >= 0.5) {
            lastCheck = time
            receiver.refresh(now: time)
        }
        control.tick(now: time)
        wake.tick(now: time)
    }
}
