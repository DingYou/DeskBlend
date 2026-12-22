import Foundation
import LoginKit

package enum UpgradeStep: UInt8, Sendable { case prepare = 1, retire }
package enum UpgradeResponse: UInt8, Sendable { case ready = 10, cleared, cancelled, denied, failed, unavailable }

extension PersonalPlan {
    /// Only the confirmed controller changes during the handoff. Neither
    /// background executable is replaced until the original service retires its grant.
    package var transitionPins: PersonalPins? {
        guard primary == .upgrade, let installed, installed.complete else { return nil }
        let pins = PersonalPins(controller: identity.pins.controller, daemon: installed.pins.daemon,
                                agent: installed.pins.agent)
        return pins.valid ? pins : nil
    }
}

/// A client reply alone is never proof that the system record is gone.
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
        case (.prepare, .ready), (.retire, .cleared): return
        case (_, .denied): throw UpgradeFailure(.owner)
        case (_, .unavailable): throw UpgradeFailure(.oldService)
        case (.retire, .failed): throw UpgradeFailure(.revoke)
        default: throw UpgradeFailure(.handoff)
        }
    }
}
