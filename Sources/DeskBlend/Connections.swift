import Foundation
import Observation

struct NearbyPeer: Identifiable, Equatable {
    let pin: String
    let name: String
    let route: Route
    var id: String { pin }
    var shortID: String { String(pin.prefix(10)).uppercased() }
}

struct Confirmation: Equatable {
    let device: NearbyPeer
    let code: String?
    let approved: Bool
    let peerAccepted: Bool
    let deadline: TimeInterval
}

@MainActor
private final class Channel {
    let id: UUID
    let pin: String
    let route: Route
    let opened: TimeInterval
    var name: String?
    var priority: PathRank?
    var peerTrustsUs = false
    var exchange = false
    var access = false
    var colorSync = false
    var brightnessSync = false
    var audio = false
    var meter = Latency()
    var metrics = TimingMetrics()
    var peer: NearbyPeer? {
        guard let name, meter.lastReply != nil else { return nil }
        return NearbyPeer(pin: pin, name: name, route: route)
    }

    init(id: UUID, pin: String, route: Route, now: TimeInterval) {
        self.id = id
        self.pin = pin
        self.route = route
        opened = now
    }
}

/// The only point where an untrusted TLS socket can become an input channel.
/// Routing always follows a verified bidirectional exchange on that socket.
@Observable @MainActor
final class Connections {
    let name: String
    private(set) var state: NetworkStatus = .idle
    private(set) var trusted: TrustedPeer?
    private(set) var online: NearbyPeer?
    private(set) var available: [NearbyPeer] = []
    private(set) var confirmation: Confirmation?
    private(set) var needsPairing: NearbyPeer?
    private(set) var dialing = false
    @ObservationIgnored private var awaitingEstablishment: (channel: UUID, pairing: UUID)?
    @ObservationIgnored var onPairingEnded: (() -> Void)?
    private var publishedLatency = Latency()
    var latency: Latency { publishedLatency.window(at: now) }
    var timings: [TimingMetrics.Stage: TimingMetrics.Summary] {
        // Aggregate only when the diagnostics view actually reads a new sample.
        guard !latency.samples.isEmpty, let activeID, let link = links[activeID] else { return [:] }
        return link.metrics.summary(now: now)
    }
    var activeMetrics: TimingMetrics? { activeID.flatMap { links[$0]?.metrics } }

    func measure<T>(_ stage: TimingMetrics.Stage, _ operation: () -> T) -> T {
        guard let metrics = activeMetrics else { return operation() }
        let start = now
        defer { metrics.record(stage, from: start, to: now) }
        return operation()
    }
    @ObservationIgnored private(set) var inputReceipt: PacketReceipt?
    @ObservationIgnored private var lastPublication: TimeInterval?
    @ObservationIgnored private var pendingPublication: Task<Void, Never>?
    private(set) var mode: LinkMode = .auto
    private(set) var port: UInt16?
    private(set) var localPin: String?
    var error: String?
    var desktopAllowed = true {
        willSet {
            // Withdraw the offer before closing the ordinary desktop gate.
            if !newValue && supportsColorSync { onColorRoute?(false) }
            if !newValue && supportsBrightnessSync { onBrightnessRoute?(false) }
            if !newValue && supportsAudio { onAudioRoute?(false) }
        }
        didSet {
            guard oldValue != desktopAllowed else { return }
            if !desktopAllowed { decline() }
            if online != nil {
                onConnectionChanged?(desktopAllowed)
                onShareRoute?(supportsExchange)
                if desktopAllowed { onColorRoute?(supportsColorSync) }
                if desktopAllowed { onBrightnessRoute?(supportsBrightnessSync) }
                if desktopAllowed { onAudioRoute?(supportsAudio) }
            }
        }
    }
    @ObservationIgnored var onAccessRoute: ((Bool) -> Void)?
    @ObservationIgnored var onAccessSignal: ((AccessSignal) -> Void)?

    @ObservationIgnored var onConnectionChanged: ((Bool) -> Void)?
    @ObservationIgnored var onNewPairing: (() -> Void)?
    @ObservationIgnored var onTrustRevoked: (() -> Void)?
    @ObservationIgnored var onRetireLogin: ((Bool) -> Void)?
    @ObservationIgnored var onCable: ((NearbyPeer) -> Void)?
    @ObservationIgnored var onRequest: ((NearbyPeer) -> Void)?
    @ObservationIgnored var onInput: ((InputCommand) -> Void)?
    @ObservationIgnored var onShareRoute: ((Bool) -> Void)?
    @ObservationIgnored var onShareSignal: ((ShareSignal) -> Void)?
    @ObservationIgnored var onColorRoute: ((Bool) -> Void)?
    @ObservationIgnored var onColorSignal: ((ColorSignal) -> Void)?
    @ObservationIgnored var onAudioRoute: ((Bool) -> Void)?
    @ObservationIgnored var onAudioSignal: ((AudioSignal) -> Void)?
    @ObservationIgnored var onBrightnessRoute: ((Bool) -> Void)?
    @ObservationIgnored var onBrightnessSignal: ((BrightnessSignal) -> Void)?
    @ObservationIgnored var onSite: (([Monitor], Bool) -> Void)?
    @ObservationIgnored var onLayout: ((LayoutUpdate) -> Void)?
    @ObservationIgnored private var transport: Transport?
    @ObservationIgnored private var links: [UUID: Channel] = [:]
    @ObservationIgnored private var activeID: UUID?
    @ObservationIgnored private var attempt: (id: UUID, state: Pairing)?
    @ObservationIgnored private var notice = CableNoticeGate()
    @ObservationIgnored private var epoch = UUID()
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var vault: any PeerStore
    let localTest: Bool
    @ObservationIgnored private(set) var controllerIdentity: DeviceIdentity?

    init(name: String, vault: any PeerStore = LocalVault(), localTest: Bool = false) {
        self.name = Self.displayName(name)
        self.vault = vault
        self.localTest = localTest
    }
    private static func displayName(_ name: String) -> String {
        let allowed = name.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) &&
            !(0x202A...0x202E).contains($0.value) && !(0x2066...0x2069).contains($0.value) }
        let display = String(String(allowed).trimmingCharacters(in: .whitespacesAndNewlines).prefix(40))
        return display.isEmpty ? "Mac" : display
    }

    func start(_ identity: DeviceIdentity, mode: LinkMode, reconnectOnly: Bool = false) {
        stop()
        trusted = nil
        guard finishRemoval() else { return }
        do { trusted = try vault.read() }
        catch { self.error = error.localizedDescription; state = .failed; return }
        if reconnectOnly && trusted == nil { error = nil; return }
        self.mode = mode
        localPin = identity.pin
        controllerIdentity = identity
        state = .starting
        error = nil
        if vault.pendingLoginCleanup { clearLocalLoginID() }
        let generation = epoch
        let service = Transport(identity: identity, mode: mode, localTest: localTest, trusted: trusted?.pin) { [weak self] event in
            guard let self, self.epoch == generation else { return }
            self.handle(event)
        }
        transport = service
        service.start()
    }
    func retryNow() {
        if online == nil { transport?.retryNow() }
    }
    func changeMode(_ value: LinkMode) {
        guard value != mode else { return }
        mode = value
        for link in Array(links.values) where !mode.allows(link.route.kind) {
            if attempt?.id == link.id { resetPairing() }
            links[link.id] = nil
        }
        refresh()
        scheduleMaintenance()
    }
    func stop(notifyRemovalOf pin: String? = nil) {
        epoch = UUID()
        timer?.cancel()
        timer = nil
        setActive(nil)
        transport?.stop(notifyRemovalOf: pin)
        transport = nil
        controllerIdentity = nil
        links = [:]
        available = []
        needsPairing = nil
        awaitingEstablishment = nil
        dialing = false
        port = nil
        state = .idle
        resetPairing()
        notice = CableNoticeGate()
    }
    // Consume each test label once, after TLS has verified the loopback socket.
    // A pending label distinguishes an unopened attempt from a retired path.
    @ObservationIgnored var nextLoopbackLabel: Route?
    var channelCount: Int { links.count }
    func connectTest(port: UInt16) {
        if localTest { transport?.dialLoopback(port: port) }
    }
    func disconnectCurrent() {
        if let activeID { remove(activeID) }
    }
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    private func handle(_ event: Transport.Event) {
        switch event {
        case .state(let state): self.state = state
        case .dialing(let active): dialing = active
        case .identityMismatch:
            if online == nil { error = "无法验证对端身份。请检查原设备，确认更换设备后再移除配对。" }
        case .listening(let port): self.port = port
        case .problem(let detail): error = detail; state = .failed
        case .opened(let id, let pin, let actual):
            let route: Route
            if localTest, actual.kind == .loopback, let label = nextLoopbackLabel {
                route = label
                nextLoopbackLabel = nil
            } else {
                route = actual
            }
            guard mode.allows(route.kind), pin != localPin, trusted == nil || trusted?.pin == pin,
                  !links.values.contains(where: { $0.pin == pin && $0.route == route }) else {
                transport?.disconnect(id)
                return
            }
            let link = Channel(id: id, pin: pin, route: route, now: now)
            links[id] = link
            send(.hello(version: 1, name: name, kind: route.kind, known: trusted?.pin == pin, token: id,
                        exchange: 1, access: 1, colorSync: 1, brightnessSync: 2, audio: 1), link)
            ping(link, now: now)
            scheduleMaintenance()
        case .closed(let id, let detail):
            guard let link = links[id] else { return }
            if activeID == id || attempt?.id == id {
                error = detail ?? "与 \(link.name ?? "对端") 的连接已断开。"
            }
            remove(id)
        case .received(let id, let packet, let receipt):
            guard let link = links[id] else { return }
            do { try receive(packet, from: link, receipt: receipt) }
            catch {
                if activeID == id || attempt?.id == id { self.error = "连接或核对信息无效，已停止共享。" }
                remove(id)
            }
        }
    }

    private func receive(_ packet: Packet, from link: Channel, receipt: PacketReceipt) throws {
        if case .hello(let version, let device, let kind, let known, let token, let exchange, let access,
                       let color, let brightness, let audio) = packet {
            guard link.name == nil, version == 1, device.utf8.count <= 512,
                  let rank = PathRank(link.route.kind, kind, link.id, token) else {
                throw WireError.protocolViolation
            }
            link.priority = rank
            link.exchange = exchange == 1
            link.access = access == 1
            link.colorSync = color == 1
            link.brightnessSync = brightness == 2
            link.audio = audio == 1
            link.name = Self.displayName(device)
            link.peerTrustsUs = known
            refresh()
            return
        }
        guard link.name != nil else { throw WireError.protocolViolation }
        switch packet {
        case .hello: throw WireError.protocolViolation
        case .ping(let token): send(.pong(token), link)
        case .pong(let token):
            let handled = now
            let first = link.meter.lastReply == nil
            let timeouts = link.meter.timeouts
            let matched = link.meter.reply(token, now: handled)
            let expired = timeouts != link.meter.timeouts
            if matched {
                if activeID == link.id {
                    if let send = receipt.probe {
                        link.metrics.probe(send, receipt: receipt, handled: handled)
                    }
                    present(link, now: handled, immediate: expired)
                }
                if first { refresh() }
            } else if expired { present(link, now: handled, immediate: true) }
        case .offer(let id, let commitment):
            guard desktopAllowed, let localPin, let device = link.peer, online == nil,
                  trusted == nil || trusted?.pin == link.pin else { send(.decline(id), link); return }
            if let ongoing = attempt {
                if ongoing.id != link.id || localPin < link.pin {
                    send(.decline(id), link)
                    return
                }
                resetPairing()
            }
            var state = Pairing(id: id, local: localPin, peer: link.pin, now: now)
            let nonce = try state.receive(commitment: commitment)
            attempt = (link.id, state)
            send(.commit(id, state.commitment), link)
            send(.reveal(id, nonce), link)
            showPairing()
            onRequest?(device)
        case .commit(let id, let digest):
            guard try current(id, link) else { return }
            guard let nonce = try attempt?.state.receive(commitment: digest) else { throw PairError.invalidOrder }
            send(.reveal(id, nonce), link)
        case .reveal(let id, let nonce):
            guard try current(id, link) else { return }
            try attempt?.state.reveal(nonce)
            showPairing()
        case .approve(let id, let digest):
            guard try current(id, link) else { return }
            try attempt?.state.peerApproved(digest)
            finishIfPossible()
        case .decline(let id):
            if attempt?.id == link.id, attempt?.state.id == id {
                resetPairing()
                error = "对端已取消本次配对。"
            } else if awaitingEstablishment?.channel == link.id, awaitingEstablishment?.pairing == id {
                awaitingEstablishment = nil
                error = "对端未能完成配对。请检查钥匙串后重新配对。"
                refresh()
            }
        case .established:
            link.peerTrustsUs = true
            refresh()
        case .forget:
            guard trusted?.pin == link.pin else { return }
            clearTrust(notify: false)
        case .site(let monitors, let ready):
            guard Monitor.validGroup(monitors) else { throw WireError.protocolViolation }
            if desktopAllowed && authorized(link) { onSite?(monitors, ready) }
        case .layout(let change):
            if desktopAllowed && authorized(link) { onLayout?(change) }
        case .access(let signal):
            if authorized(link), link.access { onAccessSignal?(signal) }
        case .share(let signal):
            if desktopAllowed, authorized(link), link.exchange { onShareSignal?(signal) }
        case .colorSync(let signal):
            if desktopAllowed, authorized(link), link.colorSync { onColorSignal?(signal) }
        case .audio(let signal):
            if desktopAllowed, authorized(link), link.audio { onAudioSignal?(signal) }
        case .brightnessSync(let signal):
            if desktopAllowed, authorized(link), link.brightnessSync { onBrightnessSignal?(signal) }
        case .input(let command):
            guard desktopAllowed && authorized(link) else { return }
            inputReceipt = receipt
            defer { inputReceipt = nil }
            onInput?(command)
        }
    }

    private func authorized(_ link: Channel) -> Bool {
        activeID == link.id && trusted?.pin == link.pin && link.peerTrustsUs && online?.pin == link.pin
    }
    var supportsAccess: Bool {
        guard online != nil, let activeID, let link = links[activeID] else { return false }
        return link.access && authorized(link)
    }

    /// Called only after the service confirmed removal. Discovery may not have
    /// loaded the peer yet. A locked keychain must not resurrect a retired ID.
    func clearLocalLoginID() {
        vault.pendingLoginCleanup = true
        guard !vault.pendingRemoval else { return }
        trusted?.access?.localLoginID = nil
        do {
            // A previous write may have failed after we cleared the in-memory
            // copy. Only a read from the store can confirm cleanup is complete.
            if var peer = try vault.read(), peer.access?.localLoginID != nil {
                peer.access?.localLoginID = nil
                try vault.save(peer)
            }
            vault.pendingLoginCleanup = false
        } catch {
            self.error = "登录授权已移除。请解锁钥匙串并重试连接，以清理本机的授权标记。"
        }
    }

    @discardableResult
    func updateAccess(_ edit: (inout AccessGrant) -> Void) -> Bool {
        guard var peer = trusted, !vault.pendingRemoval else { return false }
        var grant = peer.access ?? AccessGrant()
        edit(&grant)
        peer.access = grant
        if peer == trusted { return true }
        do {
            try vault.save(peer)
            trusted = peer
            if vault.pendingLoginCleanup { vault.pendingLoginCleanup = false }
            return true
        } catch {
            self.error = "钥匙串写入失败，授权更改未保存。请解锁钥匙串后重试。"
            return false
        }
    }

    var supportsColorSync: Bool {
        guard desktopAllowed, let activeID, let link = links[activeID] else { return false }
        return link.colorSync && authorized(link)
    }

    var supportsBrightnessSync: Bool {
        guard desktopAllowed, let activeID, let link = links[activeID] else { return false }
        return link.brightnessSync && authorized(link)
    }

    var supportsAudio: Bool {
        guard desktopAllowed, let activeID, let link = links[activeID] else { return false }
        return link.audio && authorized(link)
    }

    func audioPath() -> SharePath? {
        guard supportsAudio, let activeID else { return nil }
        return transport?.exchangePath(for: activeID)
    }

    var supportsExchange: Bool {
        guard desktopAllowed, online != nil, let activeID, let link = links[activeID] else { return false }
        return link.exchange && authorized(link)
    }
    func exchangePath() -> SharePath? {
        guard supportsExchange, let activeID else { return nil }
        return transport?.exchangePath(for: activeID)
    }
    func inputPosted() -> TimeInterval? {
        guard let inputArrival = inputReceipt?.arrived, let metrics = activeMetrics else { return nil }
        let posted = now
        metrics.record(.post, from: inputArrival, to: posted)
        return posted - inputArrival
    }

    func publish(_ packet: Packet, captured: TimeInterval? = nil) {
        guard let activeID, let link = links[activeID], authorized(link) else { return }
        switch packet {
        case .input(.event) where desktopAllowed:
            transport?.send(packet, to: link.id, started: captured ?? now, metrics: link.metrics)
        case .input, .site, .layout: if desktopAllowed { send(packet, link) }
        case .share where link.exchange && desktopAllowed: send(packet, link)
        case .colorSync where link.colorSync && desktopAllowed: send(packet, link)
        case .brightnessSync where link.brightnessSync && desktopAllowed: send(packet, link)
        case .audio where link.audio && desktopAllowed: send(packet, link)
        case .access where link.access: send(packet, link)
        default: break
        }
    }

    private func current(_ id: UUID, _ link: Channel) throws -> Bool {
        guard let attempt, attempt.id == link.id, attempt.state.id == id else { return false }
        guard !attempt.state.expired(now: now) else { throw PairError.expired }
        return true
    }

    func request(_ pin: String) {
        guard desktopAllowed, attempt == nil, online == nil, let localPin,
              trusted == nil || needsPairing?.pin == pin, let link = preferred(pin: pin) else { return }
        let state = Pairing(id: UUID(), local: localPin, peer: pin, now: now)
        error = nil
        attempt = (link.id, state)
        showPairing()
        send(.offer(state.id, state.commitment), link)
    }
    func approve() {
        guard desktopAllowed, let attempt, let link = links[attempt.id] else { return }
        do {
            guard !attempt.state.expired(now: now), let digest = try self.attempt?.state.approve() else {
                throw PairError.expired
            }
            send(.approve(attempt.state.id, digest), link)
            finishIfPossible()
        } catch { decline(); self.error = "核对码无效或已过期，请重新配对。" }
    }
    func decline() {
        if let attempt, let link = links[attempt.id] { send(.decline(attempt.state.id), link) }
        resetPairing()
    }
    private func showPairing() {
        guard let attempt, let peer = links[attempt.id]?.peer else { return }
        if confirmation == nil { scheduleMaintenance() }
        confirmation = .init(device: peer, code: attempt.state.code, approved: attempt.state.approved,
                             peerAccepted: attempt.state.peerAccepted, deadline: attempt.state.deadline)
    }
    private func resetPairing() {
        attempt = nil
        confirmation = nil
        onPairingEnded?()
    }
    private func finishIfPossible() {
        showPairing()
        guard desktopAllowed, let attempt, attempt.state.complete, let peer = links[attempt.id]?.peer else { return }
        do {
            let entry = TrustedPeer(pin: peer.pin, name: peer.name, access: AccessGrant(edgeLockMode: .direct))
            try vault.save(entry)
            trusted = entry
            awaitingEstablishment = (attempt.id, attempt.state.id)
            // A new confirmation can reuse both keys if one Mac forgot the
            // other while offline. Discard old choices before advertising.
            onNewPairing?()
            resetPairing()
            for link in links.values where link.pin == peer.pin { send(.established, link) }
            refresh()
        } catch {
            decline()
            self.error = error.localizedDescription
        }
    }
    func forget() {
        guard trusted != nil else { return }
        clearTrust(notify: true)
    }
    private func clearTrust(notify: Bool) {
        let revoked = trusted?.pin
        vault.pendingRemoval = true
        setActive(nil)
        resetPairing()
        let hadLoginGrant = trusted?.access?.localLoginID != nil
        trusted = nil
        onRetireLogin?(hadLoginGrant)
        onTrustRevoked?()
        stop(notifyRemovalOf: notify ? revoked : nil)
        _ = finishRemoval()
    }
    private func finishRemoval() -> Bool {
        guard vault.pendingRemoval else { return true }
        do {
            try vault.save(nil)
            vault.pendingRemoval = false
            vault.pendingLoginCleanup = false
            return true
        } catch {
            stop()
            state = .failed
            self.error = "已停用旧配对，钥匙串中的记录尚未删除。请解锁钥匙串后重试。"
            return false
        }
    }

    private func send(_ packet: Packet, _ link: Channel) { transport?.send(packet, to: link.id) }
    private func remove(_ id: UUID) {
        if attempt?.id == id { resetPairing() }
        if activeID == id { setActive(nil) }
        if awaitingEstablishment?.channel == id { awaitingEstablishment = nil }
        links[id] = nil
        transport?.disconnect(id)
        refresh()
        scheduleMaintenance()
    }
    private func preferred(pin: String, needsTrust: Bool = false) -> Channel? {
        links.values.filter { $0.pin == pin && $0.peer != nil && (!needsTrust || $0.peerTrustsUs) }.min {
            guard let left = $0.priority, let right = $1.priority else { return false }
            return left < right
        }
    }
    private func refresh() {
        if let trusted {
            if !available.isEmpty { available = [] }
            let chosen = preferred(pin: trusted.pin, needsTrust: true)
            setActive(chosen)
            if chosen != nil { awaitingEstablishment = nil }
            let candidate = preferred(pin: trusted.pin)
            let repair = chosen == nil && awaitingEstablishment == nil && candidate?.peerTrustsUs == false
                ? candidate?.peer : nil
            if repair != needsPairing { needsPairing = repair }

            // The dialer alone sheds validated spare paths. A mixed-version
            // listener must not start a close/reconnect loop with an old dialer.
            let initiates = localPin.map {
                RouteMaintenance.initiates(local: String($0.prefix(24)), peer: String(trusted.pin.prefix(24)))
            } ?? false
            let retired = Set(links.values.filter { channel in
                if channel.pin != trusted.pin { return true }
                return initiates && chosen != nil && channel.id != chosen?.id && channel.peer != nil
            }.map(\.id))
            for id in retired { links[id] = nil }
            transport?.maintain(trusted: trusted.pin, mode: mode, active: activeID, retiring: retired)
        } else {
            let pins = Set(links.values.map(\.pin))
            let peers = pins.compactMap { preferred(pin: $0)?.peer }.sorted {
                $0.route.kind == $1.route.kind ? $0.pin < $1.pin : $0.route.kind.rank < $1.route.kind.rank
            }
            if peers != available { available = peers }
            notice.prune(active: Set(peers.filter(\.route.kind.isDirect).map(\.pin)))
            transport?.maintain(trusted: nil, mode: mode, active: nil)
            if desktopAllowed && confirmation == nil {
                for peer in peers where notice.insert(pin: peer.pin, route: peer.route.kind) { onCable?(peer) }
            }
        }
    }
    private func setActive(_ channel: Channel?) {
        guard activeID != channel?.id else { return }
        let previous = activeID
        activeID = nil
        online = nil
        pendingPublication?.cancel()
        pendingPublication = nil
        lastPublication = nil
        publishedLatency = Latency()
        if previous != nil {
            onColorRoute?(false)
            onBrightnessRoute?(false)
            onAudioRoute?(false)
            onAccessRoute?(false)
            onShareRoute?(false)
            onConnectionChanged?(false)
        }
        if let channel, let peer = channel.peer {
            activeID = channel.id
            online = peer
            error = nil
            // Start a fresh window on path changes while keeping the most
            // recent successful heartbeat for the independent watchdog.
            channel.meter.resetWindow()
            channel.metrics = TimingMetrics()
            ping(channel, now: now)
            scheduleMaintenance()
            onConnectionChanged?(desktopAllowed)
            onShareRoute?(channel.exchange && desktopAllowed)
            onColorRoute?(channel.colorSync && desktopAllowed)
            onBrightnessRoute?(channel.brightnessSync && desktopAllowed)
            onAudioRoute?(channel.audio && desktopAllowed)
            onAccessRoute?(channel.access)
        }
    }
    private func present(_ link: Channel, now: TimeInterval, immediate: Bool = false) {
        guard activeID == link.id else { return }
        if !immediate, let lastPublication, now - lastPublication < 1 {
            guard pendingPublication == nil else { return }
            let delay = 1 - (now - lastPublication)
            pendingPublication = Task { [weak self, weak link] in
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                guard let self, let link else { return }
                self.pendingPublication = nil
                self.present(link, now: self.now)
            }
            return
        }
        pendingPublication?.cancel()
        pendingPublication = nil
        lastPublication = now
        publishedLatency = link.meter.display
    }

    private func ping(_ link: Channel, now: TimeInterval) {
        if let token = link.meter.due(now: now) {
            transport?.send(.ping(token), to: link.id, started: now)
        }
    }
    private func scheduleMaintenance() {
        timer?.cancel()
        timer = nil
        var deadline = attempt?.state.deadline ?? .infinity
        for link in links.values {
            deadline = min(deadline, (link.meter.lastReply ?? link.opened) + 4, link.meter.nextDeadline ?? .infinity)
        }
        guard deadline.isFinite else { return }
        let delay = max(0.001, deadline - now)
        timer = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard !Task.isCancelled else { return }
            self?.tick()
        }
    }
    private func tick() {
        defer { scheduleMaintenance() }
        let instant = now
        if attempt?.state.expired(now: instant) == true {
            decline()
            error = "核对码已过期，请重新配对。"
        }
        for link in Array(links.values) {
            if instant - (link.meter.lastReply ?? link.opened) >= 4 {
                if activeID == link.id { error = "对端长时间没有响应，已断开。" }
                remove(link.id)
                continue
            }
            let previous = link.meter.timeouts
            ping(link, now: instant)
            if link.meter.timeouts != previous { present(link, now: instant, immediate: true) }
        }
    }
}
