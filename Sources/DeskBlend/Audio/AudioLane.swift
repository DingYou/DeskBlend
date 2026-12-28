import Foundation
import Observation

/// Lifetime of one direction. A new peer, source, destination or consent
/// generation always gets a new buffer. Late callbacks cannot reopen it.
@MainActor @Observable final class AudioLane {
    struct Route: Equatable {
        let local: UUID
        let peer: UUID
        let device: AudioDevice
        let sending: Bool
    }

    private let links: Connections
    private(set) var route: Route?
    private(set) var connected = false
    private(set) var retrying = false
    private(set) var buffer: AudioBuffer?
    @ObservationIgnored private var pipe: AudioPipe?
    @ObservationIgnored private var ticket: UUID?
    @ObservationIgnored private var retry: Task<Void, Never>?
    @ObservationIgnored var changed: () -> Void = {}

    init(links: Connections) { self.links = links }

    func prepare(_ target: Route?) {
        guard target != route else { return }
        reset()
        route = target
        if let target { buffer = AudioBuffer(target.device.side) }
    }

    func listen(ready: Bool) {
        guard let route, !route.sending else { return }
        if !ready {
            if pipe != nil { reset(); buffer = AudioBuffer(route.device.side) }
            return
        }
        if pipe == nil && retry == nil { open(route, port: nil, ticket: UUID()) }
    }

    func dial(sender: UUID, receiver: UUID, device: String, port: UInt16, ticket: UUID) {
        guard let route, route.sending, route.local == sender, route.peer == receiver,
              route.device.id == device, self.ticket != ticket, port > 0 else { return }
        reset()
        buffer = AudioBuffer(route.device.side)
        open(route, port: port, ticket: ticket)
        changed()
    }

    private func open(_ route: Route, port: UInt16?, ticket: UUID) {
        guard let path = links.audioPath(), let buffer else { return }
        self.ticket = ticket
        let binding = AudioBinding(side: route.device.side,
                                   sender: route.sending ? route.local : route.peer,
                                   receiver: route.sending ? route.peer : route.local, ticket: ticket)
        let pipe = AudioPipe(path: path, binding: binding, buffer: buffer) { [weak self] event in
            guard let self, self.ticket == ticket else { return }
            switch event {
            case .listening(let port):
                self.links.publish(.audio(.listen(binding.side, sender: binding.sender, receiver: binding.receiver,
                                                  device: route.device.id, port: port, ticket: ticket)))
            case .connected:
                self.connected = true
                self.retrying = false
                self.changed()
            case .failed:
                self.reset()
                self.retrying = true
                if !route.sending {
                    self.retry = Task { [weak self] in
                        do { try await Task.sleep(for: .seconds(1)) } catch { return }
                        guard let self, self.route == route else { return }
                        self.retry = nil
                        self.buffer = AudioBuffer(route.device.side)
                        self.changed()
                    }
                }
                self.changed()
            }
        }
        self.pipe = pipe
        pipe.start(port: port)
    }

    private func reset() {
        ticket = nil
        pipe?.close()
        pipe = nil
        retry?.cancel()
        retry = nil
        connected = false
        retrying = false
        buffer = nil
    }
}
