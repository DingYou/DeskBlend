import Foundation

/// A single, bounded, value-only interface. There are no file paths, command
/// lines, executables, unarchived classes or password fields in the protocol.
@objc(DBLoginBrokerProtocol) package protocol LoginBrokerProtocol {
    func exchange(_ request: Data, reply: @escaping @Sendable (Data) -> Void)
}

package enum LoginRPC {
    package static let name = "local.deskblend.DeskBlend.Service"
    package static let plist = name + ".plist"
    package static let agent = "/Library/Application Support/DeskBlend/DeskBlendLogin.app"
    package static let agentPlist = "/Library/LaunchAgents/local.deskblend.DeskBlend.Login.plist"
    package static func decodeRequest(_ bytes: Data) -> LoginRequest? {
        guard (1...1024).contains(bytes.count) else { return nil }
        return try? JSONDecoder().decode(LoginRequest.self, from: bytes)
    }
    package static func decodeReply(_ bytes: Data) -> LoginReply {
        guard (1...2048).contains(bytes.count) else { return .unavailable }
        return (try? JSONDecoder().decode(LoginReply.self, from: bytes)) ?? .unavailable
    }
}

package final class LoginEndpoint: NSObject, LoginBrokerProtocol, Sendable {
    private let broker: LoginAuthority
    private let caller: @Sendable () -> LoginCaller
    package init(_ broker: LoginAuthority, caller: @escaping @Sendable () -> LoginCaller) {
        self.broker = broker
        self.caller = caller
    }
    package func exchange(_ request: Data, reply: @escaping @Sendable (Data) -> Void) {
        guard let task = LoginRPC.decodeRequest(request) else { reply(Data()); return }
        let result = broker.handle(task, from: caller())
        reply((try? JSONEncoder().encode(result)) ?? Data())
    }
}

/// Never resume the same continuation twice on timeout, interruption and a late reply.
@MainActor private final class PendingReply {
    private var reply: CheckedContinuation<LoginReply, Never>?
    private let connection: NSXPCConnection
    init(_ connection: NSXPCConnection, _ reply: CheckedContinuation<LoginReply, Never>) {
        self.connection = connection
        self.reply = reply
    }
    func finish(_ result: LoginReply) {
        guard let reply else { return }
        self.reply = nil
        connection.invalidate()
        reply.resume(returning: result)
    }
}

@MainActor
package final class LoginServiceClient {
    private let requirement: String
    private let policy: LoginPolicy

    package init?(role: LoginRole) {
        guard role != .daemon, let policy = LoginSigning.policy(for: role),
              let rule = policy.requirement(for: .daemon) else { return nil }
        self.policy = policy
        requirement = rule
    }
    package func send(_ request: LoginRequest) async -> LoginReply {
        guard policy.current else { return .unavailable }
        guard let bytes = try? JSONEncoder().encode(request), bytes.count <= 1024 else { return .denied }
        let connection = NSXPCConnection(machServiceName: policy.serviceName, options: .privileged)
        return await Self.exchange(bytes, over: connection, requirement: requirement)
    }

    static func exchange(_ bytes: Data, over connection: NSXPCConnection, requirement: String) async -> LoginReply {
        return await withCheckedContinuation { reply in
            let pending = PendingReply(connection, reply)
            connection.setCodeSigningRequirement(requirement)
            connection.remoteObjectInterface = NSXPCInterface(with: LoginBrokerProtocol.self)
            let failed: @Sendable () -> Void = { Task { @MainActor in pending.finish(.unavailable) } }
            connection.interruptionHandler = failed
            connection.invalidationHandler = failed
            connection.activate()
            // Foundation can invoke this block on an XPC queue. Do not let
            // Swift infer the caller's main actor for the error callback.
            guard let endpoint = connection.remoteObjectProxyWithErrorHandler({ @Sendable _ in failed() }) as? LoginBrokerProtocol
            else { pending.finish(.unavailable); return }
            endpoint.exchange(bytes) { data in
                Task { @MainActor in pending.finish(LoginRPC.decodeReply(data)) }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { pending.finish(.unavailable) }
        }
    }
}
