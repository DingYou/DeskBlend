import Foundation
import LoginKit
import Testing
@testable import DeskBlendLogin

/// Real lease, broker and private loopback listeners. No system console or input device.
@Suite @MainActor
struct AgentSessionTests {
    enum Interruption: CaseIterable, Sendable {
        case firstCheckout, heartbeat, slowValid, denied, slowDenied, revoked, signedIn, cancelled
    }

    @Test(arguments: Interruption.allCases)
    func listenerOnlyRestartsForTransientFailures(_ fault: Interruption) async throws {
        let store = ScratchLoginStore()
        let broker = LoginAuthority(store: store)
        let peer = String(repeating: "b", count: 64)
        _ = broker.handle(.grant(peer, .auto), from: .manager(uid: 501))
        let id = try #require(store.value?.profile.id)
        var atWindow = true
        var checkouts = 0, beats = 0
        var listeners: [LoginTransport] = []
        var running: Task<Void, Never>?
        let session = AgentSession(exchange: { request in
            switch request {
            case .checkout:
                checkouts += 1
                #expect(listeners.allSatisfy { $0.port == nil && !$0.connected })
                if fault == .firstCheckout && checkouts == 1 { return .unavailable }
            case .heartbeat(let token, _):
                beats += 1
                #expect(token == id)
                if beats > 1 || fault == .firstCheckout {
                    // Stop the replacement after it has reached its first renewal.
                    atWindow = false
                    return broker.handle(request, from: .loginAgent)
                }
                switch fault {
                case .heartbeat: return .unavailable
                case .slowValid, .slowDenied:
                    try? await Task.sleep(for: .milliseconds(1650))
                    if fault == .slowDenied { return .denied }
                case .denied: return .denied
                case .revoked: try? store.write(nil)
                case .signedIn: atWindow = false; return .unavailable
                case .cancelled: running?.cancel(); return .unavailable
                case .firstCheckout: break
                }
            default:
                Issue.record("Unexpected agent request")
                return .denied
            }
            return broker.handle(request, from: .loginAgent)
        }, atLoginWindow: { atWindow }) { identity, profile in
            #expect(profile.id == id && profile.peer == peer)
            let link = LoginTransport(identity: identity, pin: profile.peer, mode: profile.mode, server: true, localTest: true)
            listeners.append(link)
            return link
        }
        running = Task { await session.run() }
        await running?.value
        running = nil
        let shouldReopen = fault == .heartbeat || fault == .slowValid
        #expect(checkouts == (shouldReopen || fault == .firstCheckout ? 2 : 1))
        #expect(listeners.count == (shouldReopen ? 2 : 1))
        #expect(beats == (shouldReopen ? 2 : 1))
        #expect(listeners.allSatisfy { $0.port == nil && !$0.connected })
    }

    @Test func unavailableBrokerHasABoundedRetryBudgetAndNoListener() async {
        var requests = 0
        let session = AgentSession(exchange: { _ in
            requests += 1
            return requests > 4 ? .denied : .unavailable
        }, atLoginWindow: { true }) { identity, profile in
            Issue.record("Started a listener before obtaining a grant")
            return LoginTransport(identity: identity, pin: profile.peer, mode: profile.mode, server: true, localTest: true)
        }
        await session.run()
        #expect(requests == 4)
    }
}
