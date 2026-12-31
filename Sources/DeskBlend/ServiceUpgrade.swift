import Foundation
import LoginKit
import PersonalSetupKit

/// Issued locally for each accepted handoff, never selected by the requesting peer.
enum SetupControl: Equatable {
    case local
    case remote(UUID, String, LinkMode)
}

@MainActor final class ServiceUpgrade {
    let id: UUID
    let origin: SetupControl
    private let matchesGrant: (LoginProfile?) -> Bool
    private let sessionValid: () -> Bool
    private let now: () -> TimeInterval
    private var deadline: TimeInterval
    private func valid() -> Bool { !Task.isCancelled && now() < deadline && sessionValid() }
    private var expected: UpgradeStep? = .prepare
    private(set) var previous: LoginProfile?

    init(id: UUID = UUID(), origin: SetupControl, now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         matchesGrant: @escaping (LoginProfile?) -> Bool,
         valid: @escaping () -> Bool) {
        self.id = id
        self.origin = origin
        self.matchesGrant = matchesGrant
        self.now = now
        deadline = now() + 300
        sessionValid = valid
    }

    // The system helper never receives a credential or a public login profile.
    // Only the foreground user's signed application can talk to either broker.
    func handle(_ step: UpgradeStep, using operation: LoginManagement.Operation?) async -> UpgradeResponse {
        guard valid(), step == expected else { return .cancelled }
        if step == .prepare {
            deadline = now() + 15
            expected = .retire
            return .ready
        }
        expected = nil
        guard let operation else { return .unavailable }
        let status = await operation(.status)
        guard valid() else { return .cancelled }
        guard case .status(let grant) = status else { return .failure(status) }
        if let grant {
            guard grant.owner == getuid() else { return .denied }
            if case .remote(_, let pin, let mode) = origin {
                guard grant.peer == pin, grant.mode == mode else { return .failed }
            }
        }
        guard matchesGrant(grant) else { return .failed }
        if step == .readBack { return grant == previous ? .cleared : .failed }
        let confirmed = await operation(.status)
        guard valid() else { return .cancelled }
        guard case .status(let current) = confirmed else { return .failure(confirmed) }
        guard current == grant, matchesGrant(current) else { return .failed }
        previous = grant
        deadline = now() + 15
        expected = .readBack
        return .cleared
    }
}
