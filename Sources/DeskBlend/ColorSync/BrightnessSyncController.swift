import Foundation
import Observation

@MainActor @Observable final class BrightnessSyncController {
    private(set) var options = BrightnessOptions()
    private(set) var direction: ColorRole?
    private(set) var nits: Int?
    private(set) var local: ColorOffer?
    private(set) var peer: ColorOffer?
    private(set) var running = false
    private(set) var panels: [BrightnessPanelState] = []
    private(set) var warnings: [String: String] = [:]
    private let access: BrightnessAccess
    @ObservationIgnored private var connected: [ColorScreen]?
    @ObservationIgnored private var outputs: [String: BrightnessOutput] = [:]
    private let links: Connections
    private let defaults: UserDefaults
    private let source: BrightnessSource
    private let screens: @MainActor () -> [ColorScreen]
    private let clock: @MainActor () -> TimeInterval
    @ObservationIgnored private var suspended = false
    @ObservationIgnored private var terminated = false
    @ObservationIgnored private var reading: Task<Void, Never>?
    @ObservationIgnored private var sampling = BrightnessSampling()
    @ObservationIgnored private var nextRefresh: TimeInterval = 0
    @ObservationIgnored private var waitingForWakeSample = false
    @ObservationIgnored private var wakeChecks: [TimeInterval] = []
    @ObservationIgnored private var sequence: UInt64 = 0
    @ObservationIgnored private var inbox: BrightnessInbox?

    init(links: Connections, defaults: UserDefaults, source: BrightnessSource = .init(),
         access: BrightnessAccess = .system,
         screens: @escaping @MainActor () -> [ColorScreen] = ColorScreen.current,
         clock: @escaping @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.links = links
        self.defaults = defaults
        self.source = source
        self.access = access
        self.screens = screens
        self.clock = clock
        links.onBrightnessRoute = { [weak self] in self?.route($0) }
        links.onBrightnessSignal = { [weak self] in self?.receive($0) }
        route(links.supportsBrightnessSync)
    }

    private struct Saved: Codable {
        let peer: String
        let options: BrightnessOptions
    }
    private var key: String? { links.localPin.map { "brightnessSync.v2." + $0 } }
    private var legacyKey: String? { links.localPin.map { "brightnessSync.v1." + $0 } }

    func loadChoice() {
        options = .init()
        guard let key, let peer = links.trusted?.pin else { return }
        if let data = defaults.data(forKey: key) {
            guard let saved = try? JSONDecoder().decode(Saved.self, from: data), saved.peer == peer else { return }
            options = saved.options
            options.clamp()
            return
        }
        // Percentage-point trims have no portable physical meaning.
        struct Legacy: Decodable {
            struct Choice: Decodable { let enabled: Bool; let role: ColorRole }
            let peer: String
            let options: Choice
        }
        guard let legacyKey, let data = defaults.data(forKey: legacyKey),
              let old = try? JSONDecoder().decode(Legacy.self, from: data), old.peer == peer else { return }
        options = .init(enabled: old.options.enabled, role: old.options.role)
        if let migrated = try? JSONEncoder().encode(Saved(peer: peer, options: options)) {
            defaults.set(migrated, forKey: key)
        }
    }

    func forgetChoice() {
        stop(restore: true)
        options = .init()
        if let key { defaults.removeObject(forKey: key) }
        if let legacyKey { defaults.removeObject(forKey: legacyKey) }
    }

    func set(_ choice: BrightnessOptions) {
        guard let key, let peer = links.trusted?.pin, !terminated,
              options.enabled || !choice.enabled || links.supportsBrightnessSync else { return }
        var updated = choice
        updated.clamp()
        guard updated != options else { return }
        let restart = options.enabled != updated.enabled || options.role != updated.role
        if restart { stop(restore: true) }
        options = updated
        if let data = try? JSONEncoder().encode(Saved(peer: peer, options: updated)) {
            defaults.set(data, forKey: key)
        }
        if restart { start() } else { updateScreens() }
    }

    func disable() {
        var choice = options
        choice.enabled = false
        set(choice)
    }

    func suspend(_ value: Bool) {
        guard suspended != value else { return }
        suspended = value
        if value { stop(restore: false) } else { start() }
    }

    func didWake() {
        // The display can wake while the desktop is still locked. Start
        // counting only when we can actually try the first DDC read.
        waitingForWakeSample = options.enabled
    }

    func terminate() {
        guard !terminated else { return }
        terminated = true
        stop(restore: true)
        for output in outputs.values { output.finish() }
    }

    private func route(_ supported: Bool) {
        stop(restore: false)
        if links.online != nil { loadChoice() }
        if supported { start() }
    }

    private func start() {
        guard options.enabled, !running, !suspended, !terminated, links.supportsBrightnessSync else { return }
        running = true
        sampling = .init()
        if options.role == .receiver { advertise(available: false) }
        tick()
    }

    private func stop(restore: Bool) {
        if let local { links.publish(.brightnessSync(.end(local.id, restore: restore))) }
        running = false
        reading?.cancel()
        reading = nil
        local = nil
        peer = nil
        resetDirection(restore: restore)
    }

    private func resetDirection(restore: Bool = false) {
        sampling = .init()
        if restore || direction != nil { waitingForWakeSample = false }
        wakeChecks = []
        if restore && !suspended && links.desktopAllowed {
            for (id, output) in outputs {
                let name = connected?.first { $0.id == id }?.label ?? "外接屏"
                output.restore { [weak self] issue in
                    self?.warnings[id] = issue.map { name + " · " + $0.rawValue }
                }
            }
        } else if suspended || direction != nil {
            // A restore can still be reading the panel after direction cleared.
            for output in outputs.values { output.pause() }
        }
        panels = []
        connected = nil
        inbox = nil
        direction = nil
        nits = nil
        nextRefresh = 0
    }

    private func advertise(available: Bool) {
        let offer = ColorOffer(role: options.role, hasSensor: available)
        local = offer
        links.publish(.brightnessSync(.offer(offer)))
        negotiate()
    }

    private func negotiate() {
        resetDirection()
        guard let local, let peer, let pin = links.localPin, let remote = links.online?.pin,
              let winner = local.source(pin: pin, peer: peer, peerPin: remote) else { return }
        if winner == pin {
            direction = .source
        } else {
            direction = .receiver
            inbox = .init(source: peer.id, recipient: local.id, pin: remote)
        }
    }

    private func receive(_ signal: BrightnessSignal) {
        guard running, links.supportsBrightnessSync else { return }
        switch signal {
        case .offer(let offer):
            guard offer.role != nil, offer.id != peer?.id else { return }
            peer = offer
            if let local { links.publish(.brightnessSync(.offer(local))) }
            negotiate()
            tick()
        case .end(let id, let restore):
            guard peer?.id == id else { return }
            peer = nil
            resetDirection(restore: restore)
        case .sample(let sample):
            let now = clock()
            guard direction == .receiver, inbox?.accept(sample, now: now) == true else { return }
            nits = inbox?.current(now: now)
            updateScreens()
        }
    }

    func displaysChanged(retry: Bool = false) {
        for output in outputs.values { output.pause() }
        connected = nil
        panels = []
        sampling.nextRead = 0
        updateScreens(retry: retry)
    }

    private func updateScreens(retry: Bool = false, recovering: Bool = false) {
        guard running, let direction else { return }
        guard let nits, direction == .source || inbox?.current(now: clock()) == nits else {
            for output in outputs.values { output.pause() }
            panels = []
            return
        }
        if waitingForWakeSample {
            waitingForWakeSample = false
            let now = clock()
            wakeChecks = [1, 3, 6, 10].map { now + $0 }
        }
        let refresh = connected == nil || recovering
        let attached = refresh ? screens() : (connected ?? [])
        if recovering {
            // NSScreen can still be empty at the last display notification.
            for panel in panels where !attached.contains(panel.screen) { outputs[panel.id]?.pause() }
            panels.removeAll { !attached.contains($0.screen) }
        }
        connected = attached
        for screen in attached {
            if recovering, let panel = panels.first(where: { $0.id == screen.id }),
               panel.issue != .unavailable && panel.issue != .noResponse { continue }
            let target = max(0, nits + (options.offsets[screen.id] ?? 0))
            let output = outputs[screen.id] ?? BrightnessOutput(access: access)
            outputs[screen.id] = output
            if !panels.contains(where: { $0.id == screen.id }) {
                panels.append(.init(screen: screen, target: target))
            }
            output.apply(screen: screen, attached: attached, target: target, curve: options.curves[screen.id],
                         refresh: refresh, retry: retry) { [weak self] result in
                guard let self, let index = self.panels.firstIndex(where: { $0.id == result.id }) else { return }
                self.warnings[result.id] = nil
                if self.panels[index] != result { self.panels[index] = result }
            }
        }
    }

    func brightnessKeyPressed(repeated: Bool) {
        guard running, direction == .source else { return }
        let now = clock()
        sampling.keyPressed(repeated: repeated, now: now)
        tick(now: now)
    }

    func tick(now time: TimeInterval? = nil) {
        guard running else { return }
        let now = time ?? clock()
        if direction == .receiver, nits != nil, inbox?.current(now: now) == nil {
            nits = nil
            updateScreens()
        }
        if let next = wakeChecks.first, now >= next {
            wakeChecks.removeAll { $0 <= now }
            if nits != nil { updateScreens(recovering: true) }
        }
        guard options.role != .receiver, reading == nil, now >= sampling.nextRead, links.supportsBrightnessSync else { return }
        reading = Task { [weak self, source] in
            let value = BrightnessSource.nits(await source.read())
            guard let self, !Task.isCancelled, self.running, self.links.supportsBrightnessSync else { return }
            self.reading = nil
            self.accept(value, now: self.clock())
        }
    }

    private func accept(_ sample: Int?, now: TimeInterval) {
        if local == nil || (local?.hasSensor == false && sample != nil) {
            advertise(available: sample != nil)
        }
        guard direction == .source, let local, let peer, let pin = links.localPin else {
            sampling.nextRead = now + 3
            return
        }
        let value = sampling.filter(sample, current: nits, now: now)
        guard nits != value || now >= nextRefresh else { return }
        nits = value
        nextRefresh = now + 3
        sequence &+= 1
        let message = BrightnessMessage(source: local.id, recipient: peer.id, pin: pin,
                                        sequence: sequence, nits: value)
        links.publish(.brightnessSync(.sample(message)))
        updateScreens()
    }
}
