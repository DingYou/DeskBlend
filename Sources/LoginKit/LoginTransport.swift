import Foundation
import Network

/// Deliberately not the desktop protocol. Only this small envelope can reach the agent.
package enum LoginWire {
    private struct Envelope: Codable {
        let version: Int
        let entry: LoginMessage
    }
    package static func frame(_ message: LoginMessage) throws -> Data {
        let payload = try JSONEncoder().encode(Envelope(version: 1, entry: message))
        guard (1...1024).contains(payload.count) else { throw IdentityError.invalid }
        var size = UInt16(payload.count).bigEndian
        return withUnsafeBytes(of: &size) { Data($0) } + payload
    }
    package static func length(_ data: Data) -> Int? {
        guard data.count == 2 else { return nil }
        let count = data.reduce(0) { $0 << 8 | Int($1) }
        return (1...1024).contains(count) ? count : nil
    }
    package static func decode(_ data: Data, atServer: Bool) -> LoginMessage? {
        guard (1...1024).contains(data.count),
              let envelope = try? JSONDecoder().decode(Envelope.self, from: data), envelope.version == 1
        else { return nil }
        if case .stop = envelope.entry { return envelope.entry }
        return envelope.entry.toReceiver == atServer ? envelope.entry : nil
    }
}

/// One bidirectionally pinned peer, one active route, no pairing or general-purpose RPC.
/// Network.framework delivers callbacks in order on the main queue. The TLS verifier
/// has a separate queue and receives only immutable key fingerprints.
@MainActor
package final class LoginTransport {
    private static let service = "_db-login._tcp"
    private let tls = DispatchQueue(label: "local.deskblend.login.tls", qos: .userInitiated)
    private let identity: DeviceIdentity
    private let pin: String
    private let mode: LinkMode
    private let server: Bool
    private let localTest: Bool
    private var listener: NWListener?
    private var browser: NWBrowser?
    private var monitor: NWPathMonitor?
    private var available: [NWInterface] = []
    private var retry: Task<Void, Never>?
    private var opening: [ObjectIdentifier: NWConnection] = [:]
    private var active: NWConnection?
    private var outstanding = 0
    private var running = false
    package private(set) var port: UInt16?
    package private(set) var failures = 0
    package var connected: Bool { active != nil }
    package var changed: (Bool) -> Void = { _ in }
    package var message: (LoginMessage) -> Void = { _ in }
    package var failed: () -> Void = {}

    package init(identity: DeviceIdentity, pin: String, mode: LinkMode, server: Bool, localTest: Bool = false) {
        self.identity = identity
        self.pin = pin
        self.mode = mode
        self.server = server
        self.localTest = localTest
    }
    private func parameters() throws -> NWParameters {
        let p = try identity.parameters(queue: tls, pairedPin: pin, login: true)
        if localTest { p.requiredInterfaceType = .loopback }
        return p
    }
    private var name: String { "dbl-" + (server ? identity.pin : pin).prefix(24) }

    package func start(testPort: UInt16? = nil) {
        guard !running, LoginProfile.validPin(pin), pin != identity.pin else { return }
        running = true
        do {
            if server {
                let listener = try NWListener(using: parameters())
                self.listener = listener
                if !localTest { listener.service = .init(name: name, type: Self.service, domain: "local.") }
                listener.newConnectionHandler = { [weak self] connection in
                    MainActor.assumeIsolated {
                        guard let self else { connection.cancel(); return }
                        self.adopt(connection, required: nil)
                    }
                }
                listener.stateUpdateHandler = { [weak self, weak listener] state in
                    MainActor.assumeIsolated {
                        guard let self, self.running, self.listener === listener else { return }
                        switch state {
                        case .ready: self.port = listener?.port?.rawValue
                        case .failed: self.fail()
                        default: break
                        }
                    }
                }
                listener.start(queue: .main)
            } else if localTest {
                guard let testPort, let port = NWEndpoint.Port(rawValue: testPort) else { fail(); return }
                adopt(NWConnection(host: "127.0.0.1", port: port, using: try parameters()), required: nil)
            } else { browse() }
        } catch { fail() }
    }

    private func browse() {
        let browser = NWBrowser(for: .bonjour(type: Self.service, domain: "local."), using: NWParameters())
        self.browser = browser
        browser.browseResultsChangedHandler = { [weak self] _, _ in
            MainActor.assumeIsolated { self?.dial() }
        }
        browser.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated { if case .failed = state { self?.fail() } }
        }
        let monitor = NWPathMonitor()
        self.monitor = monitor
        monitor.pathUpdateHandler = { [weak self] path in
            MainActor.assumeIsolated {
                self?.available = path.availableInterfaces
                self?.dial()
            }
        }
        monitor.start(queue: .main)
        browser.start(queue: .main)
        retry = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                self?.dial()
            }
        }
    }

    private func dial() {
        guard running, active == nil, opening.isEmpty, let browser else { return }
        let links = LinkProbe.snapshot()
        var candidates: [(NWEndpoint, NWInterface, Int)] = []
        for match in browser.browseResults {
            guard case let .service(label, type, domain, scope) = match.endpoint,
                  label == name || label.hasPrefix(name + " (") else { continue }
            let scopes = match.interfaces.isEmpty ? (scope.map { [$0] } ?? available) : match.interfaces
            for nic in scopes {
                guard let route = links.route(nic), route.kind != .loopback, mode.allows(route.kind) else { continue }
                let endpoint = NWEndpoint.service(name: label, type: type, domain: domain, interface: nic)
                candidates.append((endpoint, nic, route.kind.rank))
            }
        }
        for (endpoint, nic, _) in candidates.sorted(by: { $0.2 < $1.2 }).prefix(4) {
            guard let parameters = try? parameters() else { fail(); return }
            parameters.requiredInterface = nic
            adopt(NWConnection(to: endpoint, using: parameters), required: nic)
        }
    }

    private func adopt(_ socket: NWConnection, required: NWInterface?) {
        guard running, active == nil, opening.count < 4 else { socket.cancel(); return }
        opening[ObjectIdentifier(socket)] = socket
        socket.stateUpdateHandler = { [weak self, weak socket] status in
            MainActor.assumeIsolated {
                guard let self, let socket else { return }
                switch status {
                case .ready: self.open(socket, required: required)
                case .failed, .cancelled, .waiting: self.close(socket)
                default: break
                }
            }
        }
        socket.viabilityUpdateHandler = { [weak self, weak socket] viable in
            MainActor.assumeIsolated {
                guard !viable, let self, let socket, self.active === socket else { return }
                self.close(socket)
            }
        }
        socket.start(queue: .main)
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self, weak socket] in
            guard let self, let socket, self.opening[ObjectIdentifier(socket)] != nil else { return }
            self.close(socket)
        }
    }

    private func open(_ socket: NWConnection, required: NWInterface?) {
        guard running, opening[ObjectIdentifier(socket)] != nil, active == nil,
              DeviceIdentity.peerPin(socket) == pin, let path = socket.currentPath,
              let route = LinkProbe.snapshot().resolve(path, required: required),
              localTest == (route.kind == .loopback), mode.allows(route.kind) else { close(socket); return }
        opening.removeValue(forKey: ObjectIdentifier(socket))
        for entry in opening.values { entry.cancel() }
        opening.removeAll()
        active = socket
        socket.pathUpdateHandler = { [weak self, weak socket] path in
            MainActor.assumeIsolated {
                guard let self, let socket, self.active === socket else { return }
                if LinkProbe.snapshot().resolve(path, required: required) != route { self.close(socket) }
            }
        }
        changed(true)
        receive(socket)
    }

    private func receive(_ socket: NWConnection, size: Int? = nil) {
        guard active === socket else { return }
        let count = size ?? 2
        socket.receive(minimumIncompleteLength: count, maximumLength: count) { [weak self, weak socket] data, _, done, error in
            MainActor.assumeIsolated {
                guard let self, let socket, self.active === socket else { return }
                guard error == nil, !done, let data, data.count == count else { self.close(socket); return }
                if size == nil, let length = LoginWire.length(data) {
                    self.receive(socket, size: length)
                } else if size != nil, let message = LoginWire.decode(data, atServer: self.server) {
                    self.message(message)
                    self.receive(socket)
                } else { self.close(socket) }
            }
        }
    }

    package func send(_ message: LoginMessage) {
        guard let socket = active else { return }
        guard outstanding < 16, let bytes = try? LoginWire.frame(message) else { close(socket); return }
        outstanding += 1
        let started = ProcessInfo.processInfo.systemUptime
        socket.send(content: bytes, completion: .contentProcessed { [weak self, weak socket] error in
            MainActor.assumeIsolated {
                guard let self, let socket, self.active === socket else { return }
                self.outstanding -= 1
                if error != nil || ProcessInfo.processInfo.systemUptime - started > 0.45 { self.close(socket) }
            }
        })
    }
    private func close(_ socket: NWConnection) {
        if opening.removeValue(forKey: ObjectIdentifier(socket)) != nil { failures += 1 }
        if active === socket {
            active = nil
            outstanding = 0
            changed(false)
        }
        socket.cancel()
    }
    private func fail() {
        guard running else { return }
        failures += 1
        stop()
        failed()
    }
    package func stop() {
        running = false
        retry?.cancel()
        retry = nil
        monitor?.cancel()
        monitor = nil
        browser?.cancel()
        browser = nil
        listener?.cancel()
        listener = nil
        port = nil
        for entry in opening.values { entry.cancel() }
        opening.removeAll()
        if let active { close(active) }
    }
}
