import Foundation
import Network
import Observation

struct SharePath: Sendable {
    let identity: DeviceIdentity
    let pin: String
    let host: NWEndpoint.Host
    let route: Route
    let interface: NWInterface?

    func accepts(_ path: NWPath) -> Bool {
        LinkProbe.snapshot().resolve(path, required: interface) == route
    }
    func parameters(queue: DispatchQueue, audio: Bool = false) throws -> NWParameters {
        let p = try identity.parameters(queue: queue, pairedPin: pin, audio: audio)
        if route.kind == .loopback { p.requiredInterfaceType = .loopback }
        else {
            guard let interface else { throw WireError.invalidPath }
            p.requiredInterface = interface
        }
        return p
    }
}

/// The bulk stream has no Bonjour service. Only the active authenticated
/// control connection can communicate its random port and one-time ticket.
@Observable @MainActor
final class ShareLink {
    private(set) var local: ShareOptions = .off
    private(set) var remote: ShareOptions?
    private(set) var ready = false
    private(set) var problem: String?
    var effective: ShareOptions { ready ? local.common(with: remote ?? .off) : .off }
    private(set) var generation = UUID()
    @ObservationIgnored var receive: (SharePacket) async -> Void = { _ in }
    @ObservationIgnored var changed: () -> Void = {}
    @ObservationIgnored private var localID = UUID()
    @ObservationIgnored private var peerID: UUID?
    @ObservationIgnored private var pipe: SharePipe?
    @ObservationIgnored private var retry: Task<Void, Never>?
    private let links: Connections
    var activeMetrics: TimingMetrics? { links.activeMetrics }

    init(links: Connections) {
        self.links = links
        links.onShareRoute = { [weak self] in self?.route($0) }
        links.onShareSignal = { [weak self] in self?.signal($0) }
        if links.supportsExchange { route(true) }
    }

    func set(_ value: ShareOptions) {
        guard local != value else { return }
        let shared = effective
        local = value
        localID = UUID()
        if shared.common(with: effective) != .off {
            // Keep in-flight transfers running when one permission changes.
            // Rekey the clipboard authorization.
            advertise()
            changed()
        } else {
            reset()
            advertise()
            negotiate()
        }
    }

    private func route(_ supported: Bool) {
        localID = UUID()
        peerID = nil
        remote = nil
        reset()
        if supported { advertise() }
    }
    private func advertise() { links.publish(.share(.options(localID, local))) }

    private func signal(_ signal: ShareSignal) {
        switch signal {
        case .options(let id, let options):
            guard peerID != id else { return }
            let shared = effective
            peerID = id
            remote = options
            if shared.common(with: effective) != .off {
                changed()
                return
            }
            reset()
            // One side may have selected this route before the other.
            advertise()
            negotiate()
        case .listen(let peer, let us, let port, let ticket):
            guard port > 0, peer == peerID, us == localID, !listens, wantsLink else { return }
            reset()
            open(port: port, ticket: ticket)
        }
    }
    private var wantsLink: Bool { links.supportsExchange && local.common(with: remote ?? .off) != .off }
    private var listens: Bool {
        guard let pin = links.localPin, let peer = links.online?.pin else { return false }
        return pin < peer
    }
    private func negotiate() {
        if wantsLink && listens { open(port: nil, ticket: UUID()) }
    }
    private func open(port: UInt16?, ticket: UUID) {
        guard let peerID, let path = links.exchangePath() else { failed(); return }
        let session = generation
        let pipe = SharePipe(path: path, local: localID, peer: peerID, ticket: ticket)
        self.pipe = pipe
        pipe.listening = { [weak self] port in
            guard let self, self.generation == session else { return }
            self.links.publish(.share(.listen(self.localID, peerID, port, ticket)))
        }
        pipe.connected = { [weak self] in
            guard let self, self.generation == session, self.wantsLink else { return }
            self.problem = nil
            self.ready = true
            self.changed()
        }
        pipe.received = { [weak self] packet in
            guard let self, self.generation == session, self.ready else { return }
            if case .clipboard(let header) = packet {
                guard header.sender == self.peerID, header.receiver == self.localID else { return }
            }
            await self.receive(packet)
        }
        pipe.failed = { [weak self] in
            guard let self, self.generation == session else { return }
            self.failed()
        }
        do { try pipe.start(port: port) }
        catch { failed() }
    }
    private func failed() {
        reset()
        guard wantsLink else { return }
        problem = "数据通道已中断，正在重连"
        guard listens else { return }
        retry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { self?.negotiate() }
        }
    }
    private func reset() {
        retry?.cancel()
        pipe?.close()
        pipe = nil
        generation = UUID()
        ready = false
        problem = nil
        changed()
    }
    func send(_ packet: SharePacket) async throws {
        guard ready, let pipe, wantsLink else { throw TransferError.disconnected }
        var message = packet
        if case .clipboard(var header) = packet {
            guard effective.clipboard, header.files == nil || effective.files else { throw TransferError.cancelled }
            header.sender = localID
            header.receiver = peerID
            message = .clipboard(header)
        }
        do { try await pipe.send(message) }
        catch {
            if self.pipe === pipe { failed() }
            throw error
        }
        guard self.pipe === pipe else { throw TransferError.disconnected }
    }
}

@MainActor
private final class SharePipe {
    private let path: SharePath
    private let local: UUID
    private let peer: UUID
    private let ticket: UUID
    private let io = DispatchQueue(label: "local.deskblend.share", qos: .utility)
    private var listener: NWListener?
    private var connection: NWConnection?
    private var timeout: Task<Void, Never>?
    private var reading: Task<Void, Never>?
    var listening: (UInt16) -> Void = { _ in }
    var connected: () -> Void = {}
    var received: (SharePacket) async -> Void = { _ in }
    var failed: () -> Void = {}

    init(path: SharePath, local: UUID, peer: UUID, ticket: UUID) {
        self.path = path
        self.local = local
        self.peer = peer
        self.ticket = ticket
    }
    func start(port: UInt16?) throws {
        let params = try path.parameters(queue: io)
        timeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(10))
            if !Task.isCancelled { self?.failed() }
        }
        if let port, let number = NWEndpoint.Port(rawValue: port) {
            adopt(NWConnection(host: path.host, port: number, using: params))
        } else {
            params.acceptLocalOnly = true
            let listener = try NWListener(using: params)
            self.listener = listener
            listener.newConnectionHandler = { [weak self] incoming in
                DispatchQueue.main.async {
                    guard let self, self.listener != nil, self.connection == nil else { incoming.cancel(); return }
                    self.adopt(incoming)
                }
            }
            listener.stateUpdateHandler = { [weak self] state in
                DispatchQueue.main.async {
                    guard let self, let listener = self.listener else { return }
                    switch state {
                    case .ready:
                        if let port = listener.port { self.listening(port.rawValue) }
                    case .failed: self.failed()
                    default: break
                    }
                }
            }
            listener.start(queue: io)
        }
    }
    private func adopt(_ socket: NWConnection) {
        connection = socket
        socket.stateUpdateHandler = { [weak self] state in
            DispatchQueue.main.async {
                guard let self, let socket = self.connection else { return }
                switch state {
                case .ready:
                    guard self.reading == nil, let actual = socket.currentPath, self.path.accepts(actual),
                          DeviceIdentity.peerPin(socket) == self.path.pin else { self.failed(); return }
                    self.listener?.cancel()
                    self.listener = nil
                    self.run(socket)
                case .failed, .cancelled: self.failed()
                case .waiting where self.reading != nil: self.failed()
                default: break
                }
            }
        }
        socket.pathUpdateHandler = { [weak self] updated in
            DispatchQueue.main.async {
                guard let self, self.reading != nil, !self.path.accepts(updated) else { return }
                self.failed()
            }
        }
        socket.start(queue: io)
    }

    private func run(_ socket: NWConnection) {
        reading = Task { [weak self, local, peer, ticket] in
            do {
                try await self?.send(.bind(local, peer, ticket))
                guard try await Self.read(socket) == .bind(peer, local, ticket) else { throw WireError.invalidPeer }
                try Task.checkCancellation()
                self?.timeout?.cancel()
                self?.connected()
                while !Task.isCancelled {
                    let message = try await Self.read(socket)
                    if case .bind = message { throw WireError.protocolViolation }
                    try Task.checkCancellation()
                    await self?.received(message)
                }
            } catch {
                if !Task.isCancelled { self?.failed() }
            }
        }
    }

    // Each read is bounded. Do not queue another frame while the consumer
    // is writing the previous chunk to disk.
    private nonisolated static func read(_ socket: NWConnection) async throws -> SharePacket {
        func exact(_ size: Int) async throws -> Data {
            try await withCheckedThrowingContinuation { reply in
                socket.receive(minimumIncompleteLength: size, maximumLength: size) { data, _, _, error in
                    guard error == nil, let data, data.count == size else {
                        reply.resume(throwing: WireError.stopped)
                        return
                    }
                    reply.resume(returning: data)
                }
            }
        }
        let count = try SharePacket.payloadSize(await exact(4))
        return try SharePacket.decode(await exact(count))
    }

    func send(_ packet: SharePacket) async throws {
        guard let connection else { throw WireError.stopped }
        let frame = try packet.encode()
        try await withCheckedThrowingContinuation { (reply: CheckedContinuation<Void, Error>) in
            connection.send(content: frame, completion: .contentProcessed { error in
                if let error { reply.resume(throwing: error) }
                else { reply.resume() }
            })
        }
    }
    func close() {
        timeout?.cancel()
        reading?.cancel()
        listener?.cancel()
        listener = nil
        connection?.forceCancel()
        connection = nil
        reading = nil
    }
}
