import CryptoKit
import Foundation
import SystemConfiguration

package struct LoginProfile: Codable, Equatable, Sendable {
    package let id: UUID
    package let owner: uid_t
    package let peer: String
    package let server: String
    package let mode: LinkMode

    package static func validPin(_ text: String) -> Bool {
        text.utf8.count == 64 && text.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}

/// Only the daemon and a verified LoginWindow agent receive this record.
/// The management UI only ever sees LoginProfile.
package struct LoginMaterial: Codable, Equatable, Sendable {
    package let profile: LoginProfile
    private let key: Data

    fileprivate init(owner: uid_t, peer: String, mode: LinkMode) throws {
        let fresh = P256.Signing.PrivateKey()
        key = fresh.rawRepresentation
        profile = LoginProfile(id: UUID(), owner: owner, peer: peer,
                               server: try DeviceIdentity(key: fresh).pin, mode: mode)
    }
    package func identity() throws -> DeviceIdentity {
        let identity = try DeviceIdentity(key: P256.Signing.PrivateKey(rawRepresentation: key))
        guard profile.owner != 0, LoginProfile.validPin(profile.peer), profile.server == identity.pin,
              profile.server != profile.peer else { throw IdentityError.invalid }
        return identity
    }
}

/// Only the most recent coarse result is held in the broker's memory. This
/// never describes an input, an account name or the outcome of a login.
package enum LoginCheck: String, Codable, Sendable {
    case starting, postDenied, controlDenied, bothDenied, listening, connected, networkFailed

    package static func resolve(post: Bool, control: Bool, connected: Bool) -> Self {
        switch (post, control) {
        case (false, false): .bothDenied
        case (false, true): .postDenied
        case (true, false): .controlDenied
        case (true, true): connected ? .connected : .listening
        }
    }
    package var permitted: Bool { self == .connected || self == .listening }
}

package enum LoginRequest: Codable, Sendable {
    case status, grant(String, LinkMode), revoke, checkout, validate(UUID)
    case heartbeat(UUID, LoginCheck), diagnosis(UUID)
}
package enum LoginReply: Codable, Equatable, Sendable {
    case status(LoginProfile?), material(LoginMaterial), valid, denied, unavailable
    case diagnosis(LoginCheck?)
    case keychain(Int32)
}

package protocol LoginRecordStore: Sendable {
    func read() throws -> LoginMaterial?
    func write(_ value: LoginMaterial?) throws
}

package enum LoginCaller: Equatable, Sendable {
    case rejected, manager(uid: uid_t), loginAgent

    package static func console(uid: uid_t, current: uid_t, admin: Bool) -> LoginCaller {
        uid != 0 && uid == current && admin ? .manager(uid: uid) : .rejected
    }

    // The UID comes from the XPC audit token, never a field of the request.
    package static func resolve(uid: uid_t) -> Self {
        var user: uid_t = 0
        var group: gid_t = 0
        let name = SCDynamicStoreCopyConsoleUser(nil, &user, &group) as String?
        if uid == 0 {
            return user == 0 && (name == nil || name == "loginwindow") ? .loginAgent : .rejected
        }
        guard let name, user == uid else { return .rejected }
        var groups = [Int32](repeating: -1, count: 1024)
        var count = Int32(groups.count)
        guard getgrouplist(name, Int32(bitPattern: group), &groups, &count) >= 0 else { return .rejected }
        return console(uid: uid, current: user, admin: groups.prefix(Int(count)).contains(80))
    }
}

/// XPC may call simultaneously on several connections. All store operations,
/// including read-modify-write and the owner comparison, are serialized.
package final class LoginAuthority: @unchecked Sendable {
    private let lock = NSLock()
    private let store: any LoginRecordStore
    private var recent: (id: UUID, check: LoginCheck)?
    package init(store: any LoginRecordStore) { self.store = store }

    package func handle(_ request: LoginRequest, from caller: LoginCaller) -> LoginReply {
        guard caller != .rejected else { return .denied }
        return lock.withLock {
            do {
                let current = try store.read()
                switch caller {
                case .rejected: return .denied
                case .manager(let uid):
                    guard uid != 0, current == nil || current?.profile.owner == uid else { return .denied }
                    switch request {
                    case .status: return .status(current?.profile)
                    case .diagnosis(let id):
                        guard id == current?.profile.id else { return .denied }
                        return .diagnosis(recent?.id == id ? recent?.check : nil)
                    case .grant(let pin, let mode):
                        guard LoginProfile.validPin(pin), current == nil || current?.profile.peer == pin else {
                            return .denied
                        }
                        if let current, current.profile.mode == mode { return .status(current.profile) }
                        let new = try LoginMaterial(owner: uid, peer: pin, mode: mode)
                        try store.write(new)
                        recent = nil
                        return .status(new.profile)
                    case .revoke:
                        try store.write(nil)
                        recent = nil
                        return .status(nil)
                    default: return .denied
                    }
                case .loginAgent:
                    guard let current else { return .denied }
                    switch request {
                    case .checkout:
                        _ = try current.identity()
                        recent = (current.profile.id, .starting)
                        return .material(current)
                    case .heartbeat(let id, let check):
                        guard current.profile.id == id else { return .denied }
                        recent = (id, check)
                        return .valid
                    case .validate(let id): return current.profile.id == id ? .valid : .denied
                    default: return .denied
                    }
                }
            } catch IdentityError.keychain(let status) {
                guard case .manager(let uid) = caller, uid != 0 else { return .unavailable }
                return .keychain(status)
            } catch { return .unavailable }
        }
    }
}
