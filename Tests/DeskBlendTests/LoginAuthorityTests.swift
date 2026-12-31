import CryptoKit
import Foundation
@testable import LoginKit
import Security
import Testing
@testable import DeskBlend

final class ScratchLoginStore: LoginRecordStore, @unchecked Sendable {
    var value: LoginMaterial?
    var failed = false
    func read() throws -> LoginMaterial? { value }
    func write(_ value: LoginMaterial?) throws {
        if failed { throw IdentityError.invalid }
        self.value = value
    }
}

private final class TestListener: NSObject, NSXPCListenerDelegate {
    let broker = LoginAuthority(store: ScratchLoginStore())
    var peerRequirement: String?
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        if let peerRequirement { connection.setCodeSigningRequirement(peerRequirement) }
        connection.exportedInterface = NSXPCInterface(with: LoginBrokerProtocol.self)
        let uid = connection.effectiveUserIdentifier
        connection.exportedObject = LoginEndpoint(broker) {
            guard let source = NSXPCConnection.current(), source.effectiveUserIdentifier == uid else { return .rejected }
            return .manager(uid: 503)
        }
        connection.activate()
        return true
    }
}

@Suite struct LoginAuthorityTests {
    private let admin = LoginCaller.manager(uid: 503)
    private let agent = LoginCaller.loginAgent
    private let pin = String(repeating: "a", count: 64)

    @Test func aKeychainReadFailureDoesNotMasqueradeAsADisconnectOrEraseAGrant() throws {
        struct Inaccessible: LoginRecordStore {
            func read() throws -> LoginMaterial? { throw IdentityError.keychain(errSecInteractionNotAllowed) }
            func write(_ value: LoginMaterial?) throws { Issue.record("Must never mutate an unreadable grant") }
        }
        let broker = LoginAuthority(store: Inaccessible())
        for request: LoginRequest in [.status, .revoke] {
            let reply = broker.handle(request, from: admin)
            #expect(reply == .keychain(errSecInteractionNotAllowed))
            #expect(LoginRPC.decodeReply(try JSONEncoder().encode(reply)) == reply)
        }
        #expect(broker.handle(.revoke, from: .rejected) == .denied)
        #expect(broker.handle(.checkout, from: agent) == .unavailable)
    }

    @Test func recentDiagnosticIsBoundToOneGrantAndNeverContainsInput() throws {
        let store = ScratchLoginStore()
        let broker = LoginAuthority(store: store)
        guard case .status(let profile?) = broker.handle(.grant(pin, .auto), from: admin) else {
            Issue.record("未创建授权"); return
        }
        let id = profile.id
        #expect(broker.handle(.diagnosis(id), from: admin) == .diagnosis(nil))
        #expect(broker.handle(.heartbeat(id, .postDenied), from: admin) == .denied)
        #expect(broker.handle(.heartbeat(UUID(), .connected), from: agent) == .denied)
        #expect(broker.handle(.heartbeat(id, .postDenied), from: agent) == .valid)
        #expect(broker.handle(.diagnosis(id), from: .manager(uid: 504)) == .denied)
        #expect(broker.handle(.diagnosis(id), from: agent) == .denied)
        #expect(broker.handle(.diagnosis(id), from: admin) == .diagnosis(.postDenied))
        #expect(broker.handle(.heartbeat(id, .listening), from: agent) == .valid)
        #expect(broker.handle(.diagnosis(id), from: admin) == .diagnosis(.listening))
        #expect(LoginAuthority(store: store).handle(.diagnosis(id), from: admin) == .diagnosis(nil))
        #expect(broker.handle(.revoke, from: admin) == .status(nil))
        #expect(broker.handle(.heartbeat(id, .connected), from: agent) == .denied)
        #expect(broker.handle(.diagnosis(id), from: admin) == .denied)
        guard case .status(let next?) = broker.handle(.grant(pin, .auto), from: admin) else {
            Issue.record("未重建授权"); return
        }
        #expect(broker.handle(.diagnosis(next.id), from: admin) == .diagnosis(nil))
    }

    @Test func bothPermissionsAreRequiredOnEveryCheck() {
        #expect(LoginCheck.resolve(post: false, control: false, connected: true) == .bothDenied)
        #expect(LoginCheck.resolve(post: true, control: false, connected: true) == .controlDenied)
        #expect(LoginCheck.resolve(post: false, control: true, connected: true) == .postDenied)
        #expect(LoginCheck.resolve(post: true, control: true, connected: false) == .listening)
        #expect(LoginCheck.resolve(post: true, control: true, connected: true) == .connected)
        #expect(!LoginCheck.postDenied.permitted && !LoginCheck.networkFailed.permitted)
        #expect(LoginCheck.connected.permitted && LoginCheck.listening.permitted)
    }

    @Test func separateRolesWithSingleOwner() throws {
        let vault = ScratchLoginStore()
        let broker = LoginAuthority(store: vault)
        #expect(broker.handle(.status, from: admin) == .status(nil))
        #expect(broker.handle(.checkout, from: admin) == .denied)
        #expect(broker.handle(.checkout, from: agent) == .denied)
        #expect(broker.handle(.grant(pin, .auto), from: agent) == .denied)
        #expect(broker.handle(.grant(pin, .auto), from: .rejected) == .denied)
        #expect(broker.handle(.grant(pin, .auto), from: .manager(uid: 0)) == .denied)
        let result = broker.handle(.grant(pin, .direct), from: admin)
        guard case .status(let profile?) = result else { Issue.record("无法注册"); return }
        #expect(profile.peer == pin && profile.mode == .direct && profile.server != pin)
        #expect(broker.handle(.grant(pin, .direct), from: admin) == result)
        let other = LoginCaller.manager(uid: 502)
        #expect(broker.handle(.grant(pin, .auto), from: other) == .denied)
        #expect(broker.handle(.grant(String(repeating: "b", count: 64), .auto), from: admin) == .denied)
        #expect(broker.handle(.status, from: other) == .denied)
        #expect(broker.handle(.revoke, from: agent) == .denied)
        #expect(broker.handle(.revoke, from: other) == .denied)
        guard case .material(let record) = broker.handle(.checkout, from: agent) else {
            Issue.record("登录接收端未获得独立身份"); return
        }
        #expect(try record.identity().pin == profile.server)
        #expect(broker.handle(.validate(profile.id), from: agent) == .valid)
        #expect(broker.handle(.validate(UUID()), from: agent) == .denied)
        #expect(broker.handle(.validate(profile.id), from: admin) == .denied)
        #expect(broker.handle(.revoke, from: admin) == .status(nil))
        #expect(broker.handle(.validate(profile.id), from: agent) == .denied)
        #expect(broker.handle(.checkout, from: agent) == .denied && vault.value == nil)
        #expect(broker.handle(.grant(pin, .direct), from: admin) != result)
    }

    @Test func lateOrRevokedAuthorizationsCannotExtendSession() {
        var lease = LoginLease()
        let token = UUID()
        #expect(!lease.valid(now: 0))
        lease.start(token, now: 10)
        #expect(lease.refresh(token, response: .valid, now: 11) == true)
        #expect(lease.valid(now: 13))
        #expect(lease.refresh(token, response: .valid, now: 14) == false)
        #expect(!lease.valid(now: 14))
        lease.start(token, now: 20)
        #expect(lease.refresh(UUID(), response: .valid, now: 20.2) == false)
        #expect(!lease.valid(now: 20.3))
        lease.start(token, now: 21)
        #expect(lease.refresh(token, response: .denied, now: 21.3) == false)
        #expect(!lease.valid(now: 21.4))
    }

    @Test func invalidInputAndStorageFailure() {
        let vault = ScratchLoginStore()
        let broker = LoginAuthority(store: vault)
        for bad in ["", String(repeating: "1", count: 63), String(repeating: "z", count: 64),
                    String(repeating: "Ａ", count: 64), pin + "\n"] {
            #expect(broker.handle(.grant(bad, .auto), from: admin) == .denied)
        }
        vault.failed = true
        #expect(broker.handle(.grant(pin, .lan), from: admin) == .unavailable)
        #expect(broker.handle(.checkout, from: agent) == .denied)
        #expect(LoginRPC.decodeRequest(Data(repeating: 1, count: 16000)) == nil)
        #expect(LoginRPC.decodeRequest(Data("bad".utf8)) == nil)
    }

    @Test func anonymousXPCOnlyReturnsPublicEnrollmentToManager() async throws {
        let listener = NSXPCListener.anonymous()
        let delegate = TestListener()
        listener.delegate = delegate
        listener.activate()
        let link = NSXPCConnection(listenerEndpoint: listener.endpoint)
        link.remoteObjectInterface = NSXPCInterface(with: LoginBrokerProtocol.self)
        link.activate()
        defer { link.invalidate(); listener.invalidate(); withExtendedLifetime(delegate) {} }
        func ask(_ request: LoginRequest) async throws -> LoginReply {
            let bytes = try JSONEncoder().encode(request)
            return await withCheckedContinuation { reply in
                let broker = link.remoteObjectProxyWithErrorHandler { @Sendable _ in reply.resume(returning: .unavailable) }
                guard let endpoint = broker as? LoginBrokerProtocol else { reply.resume(returning: .denied); return }
                endpoint.exchange(bytes) { response in reply.resume(returning: LoginRPC.decodeReply(response)) }
            }
        }
        guard case .status(let profile?) = try await ask(.grant(pin, .auto)) else {
            Issue.record("XPC 未返回公开授权信息"); return
        }
        #expect(profile.peer == pin && profile.mode == .auto)
        #expect(try await ask(.checkout) == .denied)
        #expect(try await ask(.revoke) == .status(nil))
    }

    @Test @MainActor func bothSidesEnforceActualCDHashOverXPC() async throws {
        var code: SecCode?
        var file: SecStaticCode?
        var info: CFDictionary?
        try #require(SecCodeCopySelf([], &code) == errSecSuccess)
        let me = try #require(code)
        try #require(SecCodeCopyStaticCode(me, [], &file) == errSecSuccess)
        let binary = try #require(file)
        try #require(SecCodeCopySigningInformation(binary, [], &info) == errSecSuccess)
        let data = try #require((info as? [String: Any])?[kSecCodeInfoUnique as String] as? Data)
        let good = "cdhash H\"\(data.map { String(format: "%02x", $0) }.joined())\""
        let bad = "cdhash H\"\(String(repeating: "0", count: 40))\""
        func check(client: String, server: String) async throws -> LoginReply {
            let listener = NSXPCListener.anonymous()
            let delegate = TestListener()
            delegate.peerRequirement = server
            listener.delegate = delegate
            listener.activate()
            let link = NSXPCConnection(listenerEndpoint: listener.endpoint)
            defer { listener.invalidate(); withExtendedLifetime(delegate) {} }
            let request = try JSONEncoder().encode(LoginRequest.status)
            return await LoginServiceClient.exchange(request, over: link, requirement: client)
        }
        #expect(try await check(client: good, server: good) == .status(nil))
        #expect(try await check(client: bad, server: good) == .unavailable)
        #expect(try await check(client: good, server: bad) == .unavailable)
        #expect(try await check(client: good, server: good) == .status(nil))
    }

    @Test func codeRequirementsAreStrictAndParseable() throws {
        for role in [LoginRole.controller, .daemon, .agent] {
            let req = try #require(LoginSigning.requirement(for: role, team: "ABCD123456"))
            var parsed: SecRequirement?
            #expect(SecRequirementCreateWithString(req as CFString, [], &parsed) == errSecSuccess)
            #expect(req.contains(role.identifier) && req.contains("ABCD123456"))
            #expect(LoginSigning.requirement(for: role, team: "BAD\" or true") == nil)
            #expect(LoginSigning.requirement(for: role, team: "") == nil)
        }
        #expect(LoginSigning.verifiedTeam(role: .daemon) == nil)
        #expect(LoginSigning.verifiedTeam(role: .agent) == nil)
        #expect(LoginCaller.console(uid: 503, current: 502, admin: true) == .rejected)
        #expect(LoginCaller.console(uid: 503, current: 503, admin: false) == .rejected)
        #expect(LoginCaller.console(uid: 503, current: 503, admin: true) == admin)
    }
}
