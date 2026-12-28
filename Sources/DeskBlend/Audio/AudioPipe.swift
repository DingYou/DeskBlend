import Foundation
import Network

struct AudioBinding: Equatable, Sendable {
    let side: AudioSide
    let sender: UUID
    let receiver: UUID
    let ticket: UUID

    func preamble(sending: Bool) -> Data {
        Data("DBA1/\(sending ? 1 : 0)/\(side.rawValue)/\(sender)/\(receiver)/\(ticket)".utf8)
    }
}

/// A directional, route-bound TLS stream. The receiver listens only when
/// it can consume audio. The sender may start the tap after mutual binding.
/// All mutable state below belongs to io. PCM never crosses the main actor.
final class AudioPipe: @unchecked Sendable {
    private static let window = 6

    enum Event: Equatable, Sendable {
        case listening(UInt16), connected, failed
    }

    private let path: SharePath
    private let binding: AudioBinding
    private let buffer: AudioBuffer
    private lazy var silence = Data(count: binding.side.bytesPerPacket)
    private let event: @MainActor @Sendable (Event) -> Void
    private let io = DispatchQueue(label: "local.deskblend.audio.stream", qos: .userInitiated)
    private var listener: NWListener?
    private var socket: NWConnection?
    private var timer: DispatchSourceTimer?
    private var stopped = false
    private var sending = false
    private var bound = false
    private var pending = 0
    private var acknowledgements = 0
    private var acknowledgedAt: TimeInterval = 0
    private var lastRead: TimeInterval = 0
    private var lastSend: TimeInterval = 0
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    init(path: SharePath, binding: AudioBinding, buffer: AudioBuffer,
         event: @escaping @MainActor @Sendable (Event) -> Void) {
        self.path = path
        self.binding = binding
        self.buffer = buffer
        self.event = event
    }

    private func report(_ value: Event) {
        DispatchQueue.main.async { [event] in event(value) }
    }

    func start(port: UInt16?) {
        io.async { [self] in
            guard !stopped, socket == nil, listener == nil, binding.side == buffer.side else { return }
            do {
                if port != nil { buffer.trackSilence() }
                let params = try path.parameters(queue: io, audio: true)
                lastRead = now
                schedule(milliseconds: 500)
                if let port {
                    guard port > 0, let number = NWEndpoint.Port(rawValue: port) else { fail(); return }
                    sending = true
                    adopt(NWConnection(host: path.host, port: number, using: params))
                } else {
                    params.acceptLocalOnly = true
                    let server = try NWListener(using: params)
                    listener = server
                    server.newConnectionHandler = { [weak self] incoming in
                        guard let self, !self.stopped, self.socket == nil else { incoming.cancel(); return }
                        self.adopt(incoming)
                    }
                    server.stateUpdateHandler = { [weak self] state in
                        guard let self, !self.stopped, let server = self.listener else { return }
                        switch state {
                        case .ready:
                            if let port = server.port { self.report(.listening(port.rawValue)) }
                        case .failed: self.fail()
                        default: break
                        }
                    }
                    server.start(queue: io)
                }
            } catch { fail() }
        }
    }

    private func adopt(_ connection: NWConnection) {
        socket = connection
        connection.stateUpdateHandler = { [weak self] state in
            guard let self, !self.stopped, let socket = self.socket else { return }
            switch state {
            case .ready:
                guard !self.bound, let actual = socket.currentPath, self.path.accepts(actual),
                      DeviceIdentity.peerPin(socket) == self.path.pin else { self.fail(); return }
                self.listener?.cancel()
                self.listener = nil
                self.bind()
            case .waiting where self.bound: self.fail()
            case .failed, .cancelled: self.fail()
            default: break
            }
        }
        connection.pathUpdateHandler = { [weak self] path in
            guard let self, self.bound, !self.path.accepts(path) else { return }
            self.fail()
        }
        connection.start(queue: io)
    }

    private func bind() {
        send(binding.preamble(sending: sending))
        let expected = binding.preamble(sending: !sending)
        read(expected.count) { pipe, preamble in
            guard preamble == expected else { pipe.fail(); return }
            pipe.bound = true
            pipe.report(.connected)
            pipe.acknowledgedAt = pipe.now
            if pipe.sending {
                pipe.schedule(milliseconds: 10)
                pipe.receiveAcknowledgements()
            } else {
                pipe.receiveHeader()
            }
        }
    }

    private func schedule(milliseconds: Int) {
        timer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: io)
        timer.schedule(deadline: .now() + .milliseconds(milliseconds),
                       repeating: .milliseconds(milliseconds), leeway: .milliseconds(1))
        timer.setEventHandler { [weak self] in self?.pump() }
        self.timer = timer
        timer.resume()
    }

    private func pump() {
        guard !stopped else { return }
        let time = now
        guard time - lastRead < (bound ? 2 : 8) else { fail(); return }
        guard bound, sending else { return }
        // At most 60 ms outstanding, even if TCP accepts buffered writes
        // faster than the other process can actually read them. A single
        // stream write can carry several framed packets, including silence.
        let capacity = Self.window - pending
        guard capacity > 0 else { return }
        var payload = Data()
        var frames = 0
        while frames < capacity, let packet = buffer.popPacket() {
            if packet.silent {
                payload.append(0)
            } else {
                payload.append(1)
                payload.append(packet.data)
            }
            frames += 1
        }
        if frames > 0 {
            send(payload)
            pending += frames
            lastSend = time
        } else if time - lastSend >= 0.4 {
            send(Data([2]))
            pending += 1
            lastSend = time
        }
    }

    static func acknowledge(_ data: Data, pending: inout Int) -> Bool {
        guard !data.isEmpty, data.count <= pending, data.allSatisfy({ $0 == 3 }) else { return false }
        pending -= data.count
        return true
    }

    // The peer can send several credits in one write. Never wait for a full batch.
    private func receiveAcknowledgements() {
        read(1, upTo: Self.window) { pipe, bytes in
            guard Self.acknowledge(bytes, pending: &pipe.pending) else { pipe.fail(); return }
            pipe.receiveAcknowledgements()
        }
    }

    private func receiveHeader() {
        read(1) { pipe, header in
            switch header.first {
            case 0: pipe.consume(pipe.silence)
            case 1: pipe.read(pipe.binding.side.bytesPerPacket) { $0.consume($1) }
            case 2: pipe.consume(nil)
            default: pipe.fail()
            }
        }
    }

    private func consume(_ packet: Data?) {
        if let packet { buffer.push(packet) }
        acknowledgements += 1
        let time = now
        if packet == nil || acknowledgements >= 4 || time - acknowledgedAt >= 0.04 {
            send(Data(repeating: 3, count: acknowledgements))
            acknowledgements = 0
            acknowledgedAt = time
        }
        receiveHeader()
    }

    private func read(_ size: Int, upTo limit: Int? = nil, then: @escaping @Sendable (AudioPipe, Data) -> Void) {
        let maximum = limit ?? size
        socket?.receive(minimumIncompleteLength: size, maximumLength: maximum) { [weak self] data, _, _, error in
            guard let self, !self.stopped else { return }
            guard error == nil, let data, (size...maximum).contains(data.count) else { self.fail(); return }
            self.lastRead = self.now
            then(self, data)
        }
    }

    private func send(_ data: Data) {
        socket?.send(content: data, completion: .contentProcessed { [weak self] error in
            if error != nil { self?.fail() }
        })
    }

    func close() { io.async { [self] in shutdown() } }
    private func fail() {
        guard !stopped else { return }
        shutdown()
        report(.failed)
    }
    private func shutdown() {
        stopped = true
        timer?.cancel()
        timer = nil
        acknowledgements = 0
        listener?.cancel()
        listener = nil
        socket?.forceCancel()
        socket = nil
    }
}
