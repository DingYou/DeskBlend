import Foundation
import LoginKit

package enum UpgradeStep: UInt8, Sendable { case prepare = 1, retire, readBack }
// `cleared` is retained on the private wire for compatibility. It now means
// that the old service validated its grant before it was stopped.
package enum UpgradeResponse: UInt8, Sendable {
    case ready = 10, cleared, cancelled, denied, failed, unavailable, keychain

    package static func failure(_ reply: LoginReply) -> Self {
        switch reply {
        case .denied: .denied
        case .keychain: .keychain
        default: .unavailable
        }
    }
}

extension PersonalPlan {
    /// Only the confirmed controller changes during the handoff. Neither
    /// background executable is replaced until the original service validates
    /// its grant and is stopped.
    package var transitionPins: PersonalPins? {
        guard let installed, installed.complete else { return nil }
        let pins = PersonalPins(controller: identity.pins.controller, daemon: installed.pins.daemon,
                                agent: installed.pins.agent, daemonSigner: installed.pins.daemonSigner,
                                agentSigner: installed.pins.agentSigner)
        return pins.valid ? pins : nil
    }
}

/// The privileged helper only advances after the old service validates its
/// grant and the helper verifies that the old job has stopped.
package struct UpgradeTransaction {
    private let exchange: (UpgradeStep) throws -> UpgradeResponse
    let verify: () throws -> Void

    package init(exchange: @escaping (UpgradeStep) throws -> UpgradeResponse,
                 verify: @escaping () throws -> Void) {
        self.exchange = exchange
        self.verify = verify
    }

    func confirm(_ step: UpgradeStep) throws {
        switch (step, try exchange(step)) {
        case (.prepare, .ready), (.retire, .cleared), (.readBack, .cleared): return
        case (_, .cancelled): throw UpgradeFailure(.session)
        case (_, .denied): throw UpgradeFailure(.owner)
        case (.readBack, .keychain): throw UpgradeFailure(.newKeychain)
        case (_, .keychain): throw UpgradeFailure(.oldKeychain)
        case (.readBack, .unavailable): throw UpgradeFailure(.newService)
        case (_, .unavailable): throw UpgradeFailure(.oldService)
        case (.retire, .failed), (.readBack, .failed): throw UpgradeFailure(.grant)
        default: throw UpgradeFailure(.handoff)
        }
    }
}
