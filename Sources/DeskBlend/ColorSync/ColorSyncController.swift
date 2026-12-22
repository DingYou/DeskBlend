import Foundation
import Observation

@MainActor @Observable
final class ColorSyncController {
    private(set) var options = ColorOptions()
    private(set) var direction: ColorRole?
    private(set) var sample: AmbientSample?
    private(set) var panels: [ColorPanelState] = []
    private(set) var running = false
    private(set) var hasSensor = false
    private(set) var peer: ColorOffer?
    private(set) var local: ColorOffer?
    private(set) var restoreWarning: String?

    private let links: Connections
    private let defaults: UserDefaults
    private let sampler: AmbientSampler
    private let output: GammaOutput
    private let screens: @MainActor () -> [ColorScreen]
    private let clock: @MainActor () -> TimeInterval
    @ObservationIgnored private var suspended = false
    @ObservationIgnored private var terminated = false
    @ObservationIgnored private var session = UUID()
    @ObservationIgnored private var polling: Task<Void, Never>?
    @ObservationIgnored private var nextRead: TimeInterval = 0
    @ObservationIgnored private var sequence: UInt64 = 0
    @ObservationIgnored private var inbox: ColorInbox?
    @ObservationIgnored private var nextFrame: TimeInterval = 0
    @ObservationIgnored private var lastFrame: TimeInterval?
    @ObservationIgnored private var drawing = false
    @ObservationIgnored private var refreshScreens = true
    @ObservationIgnored private var retryScreens = false
    @ObservationIgnored private var pendingRestore = false
    @ObservationIgnored private var generation = UUID()

    init(links: Connections, defaults: UserDefaults, sampler: AmbientSampler = AmbientSampler(),
         access: GammaAccess = .system, screens: @escaping @MainActor () -> [ColorScreen] = ColorScreen.current,
         clock: @escaping @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.links = links
        self.defaults = defaults
        self.sampler = sampler
        self.output = GammaOutput(access: access)
        self.screens = screens
        self.clock = clock
        links.onColorRoute = { [weak self] in self?.route($0) }
        links.onColorSignal = { [weak self] in self?.receive($0) }
        route(links.supportsColorSync)
    }

    private struct Saved: Codable {
        let peer: String
        let options: ColorOptions
    }
    private var key: String? { links.localPin.map { "colorSync.v1." + $0 } }

    func loadChoice() {
        guard let key, let data = defaults.data(forKey: key),
              let saved = try? JSONDecoder().decode(Saved.self, from: data),
              saved.peer == links.trusted?.pin else { options = .init(); return }
        var checked = saved.options
        checked.clamp()
        options = checked
    }

    func forgetChoice() {
        stop()
        options = .init()
        if let key { defaults.removeObject(forKey: key) }
    }

    func set(_ choice: ColorOptions) {
        guard let key, let pin = links.trusted?.pin, !terminated else { return }
        guard options.enabled || !choice.enabled || links.supportsColorSync else { return }
        var updated = choice
        updated.clamp()
        guard options != updated else { return }
        let restart = options.enabled != updated.enabled || options.role != updated.role
        options = updated
        if let saved = try? JSONEncoder().encode(Saved(peer: pin, options: options)) { defaults.set(saved, forKey: key) }
        if restart {
            stop()
            startIfReady()
        } else {
            nextFrame = 0
            tick()
        }
    }

    func disable() {
        guard options.enabled else { return }
        var disabled = options
        disabled.enabled = false
        set(disabled)
    }

    func suspend(_ value: Bool) {
        guard value != suspended else { return }
        suspended = value
        if value {
            stop()
        } else {
            if pendingRestore { displaysChanged() }
            startIfReady()
        }
    }

    private func route(_ supported: Bool) {
        stop()
        if links.online != nil { loadChoice() }
        if supported { startIfReady() }
    }

    private func startIfReady() {
        guard options.enabled, !running, !terminated, !suspended, links.supportsColorSync else { return }
        running = true
        nextRead = options.role == .receiver ? .infinity : 0
        if options.role == .receiver {
            local = .init(role: .receiver, hasSensor: false)
            advertise()
        }
        tick()
    }

    private func stop() {
        guard running else { return }
        running = false
        if local != nil { links.publish(.colorSync(.offer(.init(role: nil, hasSensor: false)))) }
        let old = session
        session = UUID()
        polling?.cancel()
        polling = nil
        Task { [sampler] in await sampler.close(session: old) }
        local = nil
        peer = nil
        sample = nil
        hasSensor = false
        resetDirection()
    }

    func terminate() {
        guard !terminated else { return }
        terminated = true
        stop()
        output.finish()
    }

    private func resetDirection() {
        generation = UUID()
        inbox = nil
        drawing = false
        lastFrame = nil
        nextFrame = 0
        refreshScreens = true
        retryScreens = false
        if direction == .receiver {
            sample = nil
            panels = []
            restore()
        }
        direction = nil
    }

    private func restore(on connected: [ColorScreen]? = nil) {
        pendingRestore = true
        output.restore(screens: connected) { [weak self] states, pending in
            let failed = states.filter { $0.issue == .restoreFailed }.map(\.screen.label)
            self?.pendingRestore = pending
            self?.restoreWarning = failed.isEmpty ? nil : "未能恢复原曲线 · " + failed.joined(separator: "、")
        }
    }

    private func advertise() {
        if running, let local { links.publish(.colorSync(.offer(local))) }
    }

    private func negotiate() {
        resetDirection()
        guard let local, let peer, let pin = links.localPin, let remote = links.online?.pin,
              let source = local.source(pin: pin, peer: peer, peerPin: remote) else { return }
        if source == pin {
            direction = .source
            nextRead = 0
        } else {
            direction = .receiver
            sample = nil
            inbox = .init(source: peer.id, recipient: local.id, pin: remote)
        }
    }

    private func receive(_ signal: ColorSignal) {
        guard running && links.supportsColorSync else { return }
        switch signal {
        case .offer(let offer):
            guard offer.id != peer?.id else { return }
            peer = offer
            // The other side might have selected this route later. Reply
            // once per peer generation, never echo an unchanged offer.
            if offer.role != nil { advertise() }
            negotiate()
            tick()
        case .sample(let message):
            guard direction == .receiver, inbox?.accept(message, now: clock()) == true else { return }
            nextFrame = 0
            tick()
        }
    }

    private func readSensor(now: TimeInterval) {
        guard options.role != .receiver, polling == nil, now >= nextRead else { return }
        let id = session
        nextRead = now + 3
        polling = Task { [weak self, sampler] in
            guard !Task.isCancelled else { return }
            let result = await sampler.poll(session: id)
            guard let self, !Task.isCancelled, self.session == id, self.running, self.links.supportsColorSync else { return }
            self.polling = nil
            if self.local == nil || self.hasSensor != result.hasSensor {
                self.hasSensor = result.hasSensor
                self.local = .init(role: self.options.role, hasSensor: result.hasSensor)
                self.advertise()
                self.negotiate()
            }
            self.nextRead = self.clock() + (self.direction == .receiver ? 30 : 3)
            guard self.direction != .receiver else { return }
            self.sample = result.sample
            guard self.direction == .source, let local = self.local, let peer = self.peer,
                  let pin = self.links.localPin else { return }
            self.sequence &+= 1
            let message = ColorMessage(source: local.id, recipient: peer.id, pin: pin,
                                       sequence: self.sequence, value: result.sample)
            self.links.publish(.colorSync(.sample(message)))
        }
    }

    func displaysChanged(retry: Bool = false) {
        guard !suspended, !terminated else { return }
        if direction != .receiver {
            // A screen can reconnect after the user switched sync off.
            if pendingRestore { restore(on: screens()) }
            return
        }
        retryScreens = retryScreens || retry
        refreshScreens = true
        nextFrame = 0
        tick()
    }

    /// Reuse the desktop lifecycle tick. No per-event work or file-transfer dependency.
    func tick(now time: TimeInterval? = nil) {
        guard running else { return }
        let now = time ?? clock()
        // Most desktop ticks have no colour work. Skip route lookups unless
        // a poll, a transition step or a sample expiry is actually due.
        let draw = now >= nextFrame && direction == .receiver
        guard (now >= nextRead || draw), links.supportsColorSync else { return }
        if now >= nextRead { readSensor(now: now) }
        guard draw else { return }
        let fresh = inbox?.current(now: now)
        if sample != fresh { sample = fresh; nextFrame = 0 }
        guard !drawing else { return }
        let current = refreshScreens ? screens() : nil
        refreshScreens = false
        drawing = true
        let token = generation
        let dt = lastFrame.map { max(now - $0, 0.01) } ?? 0.25
        lastFrame = now
        nextFrame = now + 3
        if fresh != nil, let deadline = inbox?.expiresAt { nextFrame = min(nextFrame, deadline) }
        let retry = retryScreens
        retryScreens = false
        output.draw(screens: current, retry: retry, light: fresh?.light, options: options, dt: dt) { [weak self] states, changing in
            guard let self, self.generation == token else { return }
            self.drawing = false
            if self.restoreWarning != nil && states.allSatisfy({ $0.issue == nil }) { self.restoreWarning = nil }
            if self.panels != states { self.panels = states }
            if changing { self.nextFrame = min(self.nextFrame, now + 0.25) }
            if self.nextFrame == 0 { self.tick() }
        }
    }
}
