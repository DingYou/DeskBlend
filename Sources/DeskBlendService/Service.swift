import Foundation
import LoginKit

/// No event posting, user session manipulation or network listener here.
private final class BrokerListener: NSObject, NSXPCListenerDelegate {
    private let policy: LoginPolicy
    private let broker: LoginAuthority
    init(policy: LoginPolicy) {
        self.policy = policy
        broker = LoginAuthority(store: SystemLoginStore(policy: policy))
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        let uid = connection.effectiveUserIdentifier
        let role: LoginRole = uid == 0 ? .agent : .controller
        guard policy.current, let rule = policy.requirement(for: role) else { return false }
        connection.setCodeSigningRequirement(rule)
        connection.exportedInterface = NSXPCInterface(with: LoginBrokerProtocol.self)
        connection.exportedObject = LoginEndpoint(broker) { [policy] in
            guard policy.current, NSXPCConnection.current()?.effectiveUserIdentifier == uid else { return .rejected }
            return LoginCaller.resolve(uid: uid)
        }
        connection.activate()
        return true
    }
}

@main private enum Service {
    static func main() {
        guard getuid() == 0, geteuid() == 0, let policy = LoginSigning.policy(for: .daemon) else {
            exit(EX_NOPERM)
        }
        let delegate = BrokerListener(policy: policy)
        let listener = NSXPCListener(machServiceName: policy.serviceName)
        listener.delegate = delegate
        listener.activate()
        withExtendedLifetime((listener, delegate)) { dispatchMain() }
    }
}
