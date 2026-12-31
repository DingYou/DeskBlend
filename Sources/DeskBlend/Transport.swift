import Foundation
import Network
import Synchronization

/// All mutable socket state is confined to io. Protocol state and the UI see
/// events serially on MainActor. Bounded read-ahead lets I/O proceed during
/// layout work without posting an unbounded stream of main-queue closures.
final class Transport: @unchecked Sendable {
    private static let sendWindow = 12
    enum Event: Sendable {
        case listening(UInt16)
        case state(NetworkStatus)
        case dialing(Bool)
        case identityMismatch
        case opened(UUID, String, Route)
        case received(UUID, Packet, PacketReceipt)
        case closed(UUID, String?)
        case problem(String)
    }
    private struct Candidate: Hashable {
        let endpoint: NWEndpoint
        let interface: NWInterface
        let advertisedID: String
    }
    struct Backlog: Sendable {
        var packets = 0
        var bytes = 0
        var peakPackets = 0
        var peakBytes = 0
        static let packetLimit = 512
        static let byteLimit = 128 * 1024
        // Reserve credit for one more read, including the prior partial frame.
        var canRead: Bool {
            packets + 256 <= Self.packetLimit && bytes + 16_384 + WireCodec.limit + 4 <= Self.byteLimit
        }
        mutating func add(_ count: Int, _ size: Int) {
            packets += count
            bytes += size
            peakPackets = max(peakPackets, packets)
            peakBytes = max(peakBytes, bytes)
        }
    }
    private struct Batch: Sendable {
        let packets: [Packet]
        let receipt: PacketReceipt
        let bytes: Int
    }
    private struct Pending {
        let queued: TimeInterval
        let start: TimeInterval
        var packet: Packet
        let metrics: TimingMetrics?
        var merged = false
    }
    private final class Socket: @unchecked Sendable {
        let id = UUID()
        let connection: NWConnection
        let required: NWInterface?
        let advertisedID: String?
        var pin: String?
        var route: Route?
        var decoder = WireCodec()
        var waiting: [Pending] = []
        var probes: [UInt64: ProbeSend] = [:]
        var backlog = Backlog()
        var batches: [Batch] = []
        var reading = false
        var delivering = false
        let encoder = JSONEncoder()
        let cancelled = Mutex(false)
        var outstanding = 0
        init(_ connection: NWConnection, candidate: Candidate?) {
            self.connection = connection
            required = candidate?.interface
            advertisedID = candidate?.advertisedID
        }
    }

    private let io = DispatchQueue(label: "local.deskblend.io", qos: .userInteractive)
    private let identity: DeviceIdentity
    private var routes: RouteMaintenance
    private var primary: UUID?
    private var dialing = false
    private let localTest: Bool
    private let output: @MainActor @Sendable (Event) -> Void
    private var stopped = false
    private var sockets: [UUID: Socket] = [:]
    private var listener: NWListener?
    private var browser: NWBrowser?
    private var monitor: NWPathMonitor?
    private var availableInterfaces: [NWInterface] = []
    private var candidates = Set<Candidate>()
    private var retry: DispatchSourceTimer?
    private static let service = "_deskblend._tcp"

    init(identity: DeviceIdentity, mode: LinkMode, localTest: Bool = false, trusted: String? = nil,
         output: @escaping @MainActor @Sendable (Event) -> Void) {
        self.identity = identity
        routes = RouteMaintenance(trusted: trusted, mode: mode)
        self.localTest = localTest
        self.output = output
    }

    private func emit(_ event: Event) {
        DispatchQueue.main.async { [output] in output(event) }
    }

    func start() { io.async { [self] in listen() } }

    func stop(notifyRemovalOf pin: String? = nil) {
        io.async { [self] in
            stopped = true
            retry?.cancel()
            monitor?.cancel()
            browser?.cancel()
            listener?.cancel()
            for socket in sockets.values {
                if let pin, socket.pin == pin, let bytes = try? WireCodec.encode(.forget) {
                    // Deliver revocation before FIN, even if we were the last
                    // owner of the transport. Never wait for a peer to reply.
                    socket.cancelled.withLock { $0 = true }
                    let connection = socket.connection
                    connection.send(content: bytes, contentContext: .finalMessage, isComplete: true,
                                    completion: .contentProcessed { _ in connection.cancel() })
                    io.asyncAfter(deadline: .now() + 1) { connection.cancel() }
                    sockets[socket.id] = nil
                } else { close(socket) }
            }
            candidates = []
        }
    }

    /// Use only the authorized socket's resolved address and interface. The
    /// peer is allowed to specify a port, never an arbitrary host to dial.
    func exchangePath(for id: UUID) -> SharePath? {
        io.sync {
            guard !stopped, let socket = sockets[id], let route = socket.route, let pin = socket.pin,
                  let path = socket.connection.currentPath, case .hostPort(let remote, _) = path.remoteEndpoint
            else { return nil }
            let interface = socket.required ?? path.availableInterfaces.first { $0.name == route.name }
            guard route.kind == .loopback || interface != nil else { return nil }
            return SharePath(identity: identity, pin: pin, host: remote, route: route, interface: interface)
        }
    }

    func disconnect(_ id: UUID) {
        io.async { [self] in if let socket = sockets[id] { close(socket) } }
    }

    private func listen() {
        guard !stopped, listener == nil else { return }
        do {
            let parameters = try identity.parameters(queue: io)
            parameters.acceptLocalOnly = true
            if localTest { parameters.requiredInterfaceType = .loopback }
            let listener = try NWListener(using: parameters)
            self.listener = listener
            if !localTest {
                listener.service = .init(name: identity.serviceName, type: Self.service, domain: "local.")
            }
            listener.newConnectionHandler = { [weak self] in
                guard let self, !self.stopped, self.sockets.count < 12 else { $0.cancel(); return }
                self.adopt($0, candidate: nil)
            }
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                guard let self, !self.stopped else { return }
                switch state {
                case .ready:
                    if let port = listener?.port { self.emit(.listening(port.rawValue)) }
                    if self.localTest { self.emit(.state(.browsing)) }
                case .waiting(let error): self.report(error, waiting: true)
                case .failed(let error): self.report(error, waiting: false)
                default: break
                }
            }
            listener.start(queue: io)
            if !localTest { browse() }
        } catch { emit(.problem(error.localizedDescription)) }
    }

    private func report(_ error: NWError, waiting: Bool) {
        switch error {
        case .dns(let code) where code == -65570, .dns(let code) where code == -65555:
            emit(.state(.blocked))
        case .posix(.EACCES), .posix(.EPERM):
            emit(.state(.blocked))
        default:
            emit(.state(waiting ? .starting : .failed))
            if !waiting { emit(.problem("网络服务暂不可用（\(error.localizedDescription)）")) }
        }
    }

    /// Bonjour can temporarily append " (2)" after an interface or listener
    /// restart. Keep the full endpoint for resolution and pin the base name.
    static func advertisementID(_ name: String) -> String? {
        let base = String(name.prefix(27))
        guard base.count == 27, base.hasPrefix("db-"), base.dropFirst(3).allSatisfy(\.isHexDigit) else { return nil }
        let suffix = name.dropFirst(27)
        if suffix.isEmpty { return base }
        guard suffix.hasPrefix(" ("), suffix.last == ")",
              let count = Int(suffix.dropFirst(2).dropLast()), count >= 2 else { return nil }
        return base
    }

    /// A service can initially arrive without a scope. In that case resolve
    /// it independently on each permitted interface, never on an unbound path.
    static func scopes<T>(_ published: [T], hint: T?, available: [T]) -> [T] {
        if !published.isEmpty { return published }
        if let hint { return [hint] }
        return available
    }

    /// Only the initiating endpoint retires spare sockets. An older initiator
    /// would otherwise redial its spare path indefinitely.
    func maintain(trusted: String?, mode: LinkMode, active: UUID?, retiring: Set<UUID> = []) {
        io.async { [self] in
            guard !stopped else { return }
            let changed = routes.trusted != trusted || routes.mode != mode || primary != active
            routes.trusted = trusted
            routes.mode = mode
            if changed {
                primary = active
                routes.select(active.flatMap { sockets[$0]?.route?.kind })
            }
            for socket in sockets.values {
                if retiring.contains(socket.id) {
                    if let index = socket.required?.index { routes.retire(index) }
                    close(socket, retrying: false)
                } else if let peer = socket.advertisedID, !routes.includes(peer) {
                    close(socket, retrying: false)
                } else if let route = socket.route, !mode.allows(route.kind) {
                    close(socket, retrying: false)
                }
            }
            if changed {
                retry?.cancel()
                retry = nil
                if let browser { updateCandidates(browser.browseResults, force: true) }
            }
            updateDialing()
        }
    }

    func retryNow() {
        io.async { [self] in
            guard !stopped, primary == nil, let browser else { return }
            updateCandidates(browser.browseResults, force: true)
        }
    }

    private func updateDialing() {
        let pending = !stopped && primary == nil && sockets.values.contains { $0.pin == nil && $0.required != nil }
        if pending != dialing {
            dialing = pending
            emit(.dialing(pending))
        }
    }

    private func updateCandidates(_ results: Set<NWBrowser.Result>, force: Bool = false) {
        guard !stopped else { return }
        var peers = Set<Candidate>()
        for result in results {
            guard case let .service(name, type, domain, hint) = result.endpoint,
                  let peer = Self.advertisementID(name), routes.includes(peer),
                  RouteMaintenance.initiates(local: identity.serviceName, peer: peer) else { continue }
            // Exactly one endpoint initiates, independent of which Mac will
            // drive the cursor. Each possible physical route is probed.
            let scopes = Self.scopes(result.interfaces, hint: hint, available: availableInterfaces)
            for interface in scopes {
                let endpoint = NWEndpoint.service(name: name, type: type, domain: domain, interface: interface)
                peers.insert(Candidate(endpoint: endpoint, interface: interface, advertisedID: peer))
            }
        }
        guard force || candidates != peers else { return }
        candidates = peers
        routes.refresh(indices: Set(peers.map { $0.interface.index }))
        retry?.cancel()
        retry = nil
        dialAvailable()
    }

    private func browse() {
        let parameters = NWParameters()
        parameters.includePeerToPeer = false
        let browser = NWBrowser(for: .bonjour(type: Self.service, domain: "local."), using: parameters)
        self.browser = browser
        browser.stateUpdateHandler = { [weak self] state in
            guard let self, !self.stopped else { return }
            switch state {
            case .ready: self.emit(.state(.browsing))
            case .waiting(let error): self.report(error, waiting: true)
            case .failed(let error): self.report(error, waiting: false)
            default: break
            }
        }
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            self?.updateCandidates(results)
        }
        browser.start(queue: io)
        let monitor = NWPathMonitor()
        self.monitor = monitor
        monitor.pathUpdateHandler = { [weak self, weak browser] path in
            guard let self, !self.stopped, let browser else { return }
            let changed = Set(self.availableInterfaces) != Set(path.availableInterfaces)
            self.availableInterfaces = path.availableInterfaces
            self.updateCandidates(browser.browseResults, force: changed)
        }
        monitor.start(queue: io)
    }

    private func scheduleRetry() {
        guard !stopped, retry == nil, !candidates.isEmpty else { return }
        let timer = DispatchSource.makeTimerSource(queue: io)
        timer.schedule(deadline: .now() + .seconds(routes.retryDelay()), leeway: .milliseconds(100))
        timer.setEventHandler { [weak self] in
            self?.retry?.cancel()
            self?.retry = nil
            self?.dialAvailable()
        }
        timer.resume()
        retry = timer
    }

    private func dialAvailable() {
        guard !stopped, !candidates.isEmpty else { return }
        let links = LinkProbe.snapshot()
        for candidate in candidates {
            guard sockets.count < 12, let route = links.route(candidate.interface),
                  routes.shouldDial(route.kind, index: candidate.interface.index), !sockets.values.contains(where: {
                      $0.required?.index == candidate.interface.index && $0.advertisedID == candidate.advertisedID
                  }) else { continue }
            dial(candidate.endpoint, candidate: candidate)
        }
    }

    /// Used only by the loopback acceptance test. It cannot address another host.
    func dialLoopback(port: UInt16) {
        io.async { [self] in
            guard localTest, !stopped, let port = NWEndpoint.Port(rawValue: port) else { return }
            dial(.hostPort(host: .ipv4(.loopback), port: port), candidate: nil)
        }
    }

    private func dial(_ endpoint: NWEndpoint, candidate: Candidate?, retryBind: Bool = true) {
        do {
            let parameters = try identity.parameters(queue: io)
            if let candidate { parameters.requiredInterface = candidate.interface }
            if localTest {
                parameters.requiredInterfaceType = .loopback
                if !retryBind {
                    parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
                }
            }
            adopt(NWConnection(to: endpoint, using: parameters), candidate: candidate, retryBind: retryBind)
        } catch { emit(.problem(error.localizedDescription)) }
    }

    private func adopt(_ connection: NWConnection, candidate: Candidate?, retryBind: Bool = false) {
        let socket = Socket(connection, candidate: candidate)
        sockets[socket.id] = socket
        updateDialing()
        connection.stateUpdateHandler = { [weak self, weak socket] state in
            guard let self, let socket, self.sockets[socket.id] != nil else { return }
            switch state {
            case .ready: self.ready(socket)
            case .waiting(.posix(.EADDRINUSE)), .failed(.posix(.EADDRINUSE)):
                // Production candidates use the normal backoff. The isolated
                // loopback dialer has no discovery timer, so rebind once.
                let again = self.localTest && retryBind && socket.pin == nil && !self.stopped
                let endpoint = socket.connection.endpoint
                self.close(socket, "本机端口暂不可用", retrying: !again)
                if again {
                    self.io.asyncAfter(deadline: .now() + .milliseconds(100)) { [weak self] in
                        guard let self, !self.stopped else { return }
                        self.dial(endpoint, candidate: candidate, retryBind: false)
                    }
                }
            case .failed(let err): self.close(socket, err.localizedDescription)
            case .waiting(let err) where socket.pin != nil: self.close(socket, err.localizedDescription)
            case .cancelled: self.close(socket)
            default: break
            }
        }
        connection.viabilityUpdateHandler = { [weak self, weak socket] viable in
            guard let self, let socket, socket.pin != nil, !viable else { return }
            self.close(socket, "连接已中断")
        }
        connection.pathUpdateHandler = { [weak self, weak socket] path in
            guard let self, let socket, let route = socket.route else { return }
            if LinkProbe.snapshot().resolve(path, required: socket.required) != route {
                self.close(socket, "网络路径发生变化")
            }
        }
        connection.start(queue: io)
        io.asyncAfter(deadline: .now() + 7) { [weak self, weak socket] in
            guard let self, let socket, socket.pin == nil else { return }
            self.close(socket, "TLS 连接超时")
        }
    }

    private func ready(_ socket: Socket) {
        guard socket.pin == nil, let fingerprint = DeviceIdentity.peerPin(socket.connection),
              fingerprint != identity.pin, routes.trusted == nil || routes.trusted == fingerprint,
              socket.advertisedID == nil || socket.advertisedID == "db-" + fingerprint.prefix(24) else {
            if routes.trusted != nil && (socket.required != nil || localTest) { emit(.identityMismatch) }
            close(socket, "身份验证失败")
            return
        }
        guard let path = socket.connection.currentPath,
              let route = LinkProbe.snapshot().resolve(path, required: socket.required),
              localTest == (route.kind == .loopback), routes.mode.allows(route.kind) else {
            close(socket, "实际连接未经过允许的接口")
            return
        }
        socket.route = route
        socket.pin = fingerprint
        emit(.opened(socket.id, fingerprint, route))
        updateDialing()
        receive(socket)
    }

    func backlog(for id: UUID) -> Backlog { io.sync { sockets[id]?.backlog ?? Backlog() } }

    private func receive(_ socket: Socket) {
        guard sockets[socket.id] != nil, !stopped, !socket.reading, socket.backlog.canRead else { return }
        socket.reading = true
        socket.connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self, weak socket] bytes, _, done, error in
            guard let self, let socket, self.sockets[socket.id] != nil else { return }
            socket.reading = false
            do {
                let arrival = ProcessInfo.processInfo.systemUptime
                let total = socket.decoder.bufferedBytes + (bytes?.count ?? 0)
                let packets = try socket.decoder.append(bytes ?? Data())
                guard packets.count <= 256 else { throw WireError.overload }
                if !packets.isEmpty {
                    let receipt = PacketReceipt(arrived: arrival, decoded: ProcessInfo.processInfo.systemUptime)
                    // Revocation is a barrier. Drop queued input, but do not
                    // lose a peer's final forget when EOF arrives in this read.
                    if packets.contains(.forget) {
                        self.emit(.received(socket.id, .forget, receipt))
                        self.close(socket, retrying: false)
                        return
                    }
                    let size = total - socket.decoder.bufferedBytes
                    socket.backlog.add(packets.count, size)
                    socket.batches.append(Batch(packets: packets, receipt: receipt, bytes: size))
                    self.deliver(socket)
                }
                if done || error != nil { self.close(socket, error?.localizedDescription) }
                else { self.receive(socket) }
            } catch { self.close(socket, "收到无效的消息") }
        }
    }

    private func deliver(_ socket: Socket) {
        guard !socket.delivering, let first = socket.batches.first else { return }
        socket.delivering = true
        // Never wait to collect a batch. Only catch up if the main queue has
        // already fallen behind. Keep the oldest receipt and charge the
        // original packets/bytes until this whole group has been delivered.
        let behind = socket.backlog.packets >= 8 && ProcessInfo.processInfo.systemUptime - first.receipt.decoded >= 0.004
        var events: [Event] = []
        var originals: [InputCommand] = []
        func finishMotion() {
            guard !originals.isEmpty, case .received(let id, let packet, var receipt) = events.last else { return }
            receipt.originalMoves = originals
            events[events.count - 1] = .received(id, packet, receipt)
            originals = []
        }
        var count = 0, bytes = 0, consumed = 0
        for batch in socket.batches {
            if consumed > 0 && (!behind || count + batch.packets.count > 64 || events.count >= 16) { break }
            count += batch.packets.count
            bytes += batch.bytes
            consumed += 1
            for packet in batch.packets {
                if behind, case .received(_, let previous, let receipt) = events.last,
                   let combined = previous.combined(with: packet),
                   case .input(let first) = previous, case .input(let next) = packet {
                    if originals.isEmpty { originals.append(first) }
                    originals.append(next)
                    events[events.count - 1] = .received(socket.id, combined, receipt)
                    continue
                }
                finishMotion()
                var receipt = batch.receipt
                if case .pong(let token) = packet { receipt.probe = socket.probes.removeValue(forKey: token) }
                events.append(.received(socket.id, packet, receipt))
            }
        }
        finishMotion()
        socket.batches.removeFirst(consumed)
        DispatchQueue.main.async { [weak self, socket, events, count, bytes] in
            guard let self else { return }
            for event in events {
                guard !socket.cancelled.withLock({ $0 }) else { return }
                self.output(event)
            }
            self.io.async {
                guard self.sockets[socket.id] != nil else { return }
                socket.backlog.packets -= count
                socket.backlog.bytes -= bytes
                socket.delivering = false
                self.deliver(socket)
                self.receive(socket)
            }
        }
    }

    func send(_ packet: Packet, to id: UUID, started: TimeInterval = ProcessInfo.processInfo.systemUptime,
              metrics: TimingMetrics? = nil) {
        io.async { [self] in
            guard !stopped, let socket = sockets[id], socket.pin != nil else { return }
            // A later sample supersedes this one. Never queue it behind input
            // or let a stale colour update trip the transport's watchdog.
            if socket.outstanding >= Self.sendWindow || !socket.waiting.isEmpty {
                switch packet {
                case .colorSync(.sample), .brightnessSync(.sample): return
                default: break
                }
            }
            if var last = socket.waiting.last, let merged = last.packet.combined(with: packet) {
                last.packet = merged
                last.merged = true
                socket.waiting[socket.waiting.count - 1] = last
                return
            }
            if socket.waiting.count >= 256 { close(socket, "发送拥堵，已中止共享"); return }
            socket.waiting.append(Pending(queued: ProcessInfo.processInfo.systemUptime, start: started,
                                          packet: packet, metrics: metrics))
            flush(socket)
        }
    }

    private func flush(_ socket: Socket) {
        while socket.outstanding < Self.sendWindow, !socket.waiting.isEmpty {
            let pending = socket.waiting.removeFirst()
            let encoding = ProcessInfo.processInfo.systemUptime
            guard encoding - pending.queued < 0.35,
                  let bytes = try? WireCodec.encode(pending.packet, using: socket.encoder) else {
                close(socket, "消息已过期或过大")
                return
            }
            socket.outstanding += 1
            let submitted = ProcessInfo.processInfo.systemUptime
            socket.connection.send(content: bytes, completion: .contentProcessed { [weak self, weak socket] error in
                guard let self, let socket, self.sockets[socket.id] != nil else { return }
                if let error { self.close(socket, error.localizedDescription); return }
                socket.outstanding -= 1
                self.flush(socket)
            })
            switch pending.packet {
            case .ping(let token):
                socket.probes = socket.probes.filter { submitted - $0.value.start < Latency.timeout }
                if socket.probes.count < 4 {
                    socket.probes[token] = ProbeSend(start: pending.start, encoding: encoding, submitted: submitted)
                }
            case .input(.event):
                pending.metrics?.record(pending.merged ? .merged : .capture, from: pending.start, to: submitted)
            default: break
            }
        }
    }

    private func close(_ socket: Socket, _ detail: String? = nil, retrying: Bool = true) {
        guard sockets.removeValue(forKey: socket.id) != nil else { return }
        socket.cancelled.withLock { $0 = true }
        socket.connection.cancel()
        emit(.closed(socket.id, detail))
        updateDialing()
        guard !stopped, retrying, socket.required != nil, primary != socket.id else { return }
        // The primary's loss is handled immediately when selection changes.
        // Failed candidate probes use a single backoff timer.
        if let index = socket.required?.index, candidates.contains(where: { $0.interface.index == index }) {
            scheduleRetry()
        }
    }
}
