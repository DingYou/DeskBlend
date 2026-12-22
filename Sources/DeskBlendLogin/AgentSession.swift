import Foundation
import LoginKit

/// Exists only in a launchd LoginWindow session. The code has no path to
/// register a peer, run commands or adopt a logged-in user's GUI session.
@MainActor
final class AgentSession {
    private enum Next { case stop, retry }
    private let exchange: (LoginRequest) async -> LoginReply
    private let atLoginWindow: () -> Bool
    private let makeTransport: (DeviceIdentity, LoginProfile) -> LoginTransport
    private let receiver = LoginReceiver()
    private var lease = LoginLease()
    private var channel: LoginTransport?
    private var failed = false
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    init(exchange: @escaping (LoginRequest) async -> LoginReply,
         atLoginWindow: @escaping () -> Bool,
         makeTransport: @escaping (DeviceIdentity, LoginProfile) -> LoginTransport) {
        self.exchange = exchange
        self.atLoginWindow = atLoginWindow
        self.makeTransport = makeTransport
    }

    convenience init(_ service: LoginServiceClient) {
        self.init(exchange: service.send, atLoginWindow: { ConsoleState.atLoginWindow }) { identity, profile in
            LoginTransport(identity: identity, pin: profile.peer, mode: profile.mode, server: true)
        }
        LoginDevice().attach(to: receiver)
        receiver.allowed = { [weak self] in
            guard let self, self.channel?.connected == true, self.lease.valid(now: self.now),
                  ConsoleState.atLoginWindow, LoginDevice.permitted() else { return nil }
            return .loginWindow
        }
        receiver.send = { [weak self] message in self?.channel?.send(message) }
    }

    func run() async {
        // LoginWindow can appear before the console dictionary and the service
        // are ready. Never accept a connection until both have been verified.
        for _ in 0..<20 where !atLoginWindow() {
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
        }
        for delay in [0, 1, 2, 4] {
            guard !Task.isCancelled, atLoginWindow() else { return }
            if delay > 0 {
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            }
            guard !Task.isCancelled, atLoginWindow() else { return }
            let reply = await exchange(.checkout)
            if reply == .unavailable { continue }
            guard !Task.isCancelled, case .material(let record) = reply else { return }
            failed = false
            if await receive(record) == .stop { return }
        }
    }

    private func receive(_ record: LoginMaterial) async -> Next {
        guard atLoginWindow(),
              let identity = try? record.identity() else { return .stop }
        let profile = record.profile
        lease.start(profile.id, now: now)
        let link = makeTransport(identity, profile)
        channel = link
        link.message = { [weak self, weak link] message in
            guard let self, let link, self.channel === link else { return }
            self.receiver.receive(message, now: self.now)
        }
        link.changed = { [weak self, weak link] online in
            guard let self, let link, self.channel === link else { return }
            self.receiver.reset()
            if online { self.receiver.announce(now: self.now) }
        }
        link.failed = { [weak self, weak link] in
            guard let self, let link, self.channel === link else { return }
            self.failed = true
        }
        link.start()
        let renewal = Task { await renew(profile.id, on: link) }
        defer { renewal.cancel() }
        while !failed, !Task.isCancelled, lease.valid(now: now), atLoginWindow() {
            if link.connected { receiver.refresh(now: now) }
            do { try await Task.sleep(for: .milliseconds(receiver.active ? 50 : 350)) } catch { break }
        }
        // Tear down before waiting for a late response. It can prohibit a retry,
        // but can never extend the old lease or bring the receiver back online.
        receiver.cancel()
        link.stop()
        channel = nil
        guard !Task.isCancelled, atLoginWindow() else { return .stop }
        if failed {
            renewal.cancel()
            let reply = await exchange(.heartbeat(profile.id, .networkFailed))
            return reply == .valid || reply == .unavailable ? .retry : .stop
        }
        return await renewal.value
    }

    private func renew(_ id: UUID, on link: LoginTransport) async -> Next {
        while !Task.isCancelled {
            do { try await Task.sleep(for: .seconds(1)) } catch { return .stop }
            guard atLoginWindow() else { return .stop }
            guard lease.valid(now: now) else { return .retry }
            let grant = LoginDevice.check(connected: link.connected)
            let check: LoginCheck = grant.permitted && link.port == nil ? .starting : grant
            let reply = await exchange(.heartbeat(id, check))
            guard !Task.isCancelled else { return .stop }
            if !lease.refresh(id, response: reply, now: now) {
                return reply == .unavailable || reply == .valid ? .retry : .stop
            }
        }
        return .stop
    }
}
