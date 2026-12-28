import Foundation
import LoginKit
import Security

/// The only arguments accepted for a system change. No executable, folder,
/// shell expression, or service definition is supplied by the caller.
package struct PersonalRequest: Sendable, Equatable {
    package let action: PersonalAction
    package let pid: pid_t
    package let uid: uid_t
    private let controller: String
    private let prior: String
    package let handoffID: UUID?
    package var upgradeID: UUID? { action == .upgrade ? handoffID : nil }

    package init(_ action: PersonalAction, plan: PersonalPlan, pid: pid_t, uid: uid_t) throws {
        guard plan.permits(action) else { throw SetupError.changed }
        var values = [action.rawValue, String(pid), String(uid), plan.identity.pins.controller, plan.stamp]
        if action == .upgrade || action == .uninstall {
            values.append(UUID().uuidString)
        }
        try self.init(arguments: values)
    }

    package init(arguments: [String]) throws {
        guard let first = arguments.first, let action = PersonalAction(rawValue: first),
              arguments.count == 5 || ((action == .upgrade || action == .uninstall) && arguments.count == 6),
              let pid = pid_t(arguments[1]), pid > 1, String(pid) == arguments[1],
              let uid = uid_t(arguments[2]), uid != 0, String(uid) == arguments[2],
              Self.hex(arguments[3], count: 40), Self.hex(arguments[4], count: 64)
        else { throw SetupError.unauthorized }
        if arguments.count == 6 {
            guard action == .upgrade || action == .uninstall,
                  let id = UUID(uuidString: arguments[5]), id.uuidString == arguments[5] else {
                throw SetupError.unauthorized
            }
            handoffID = id
        } else {
            guard action != .upgrade else { throw SetupError.unauthorized }
            handoffID = nil
        }
        self.action = action
        self.pid = pid
        self.uid = uid
        controller = arguments[3]
        prior = arguments[4]
    }

    package var arguments: [String] {
        [action.rawValue, String(pid), String(uid), controller, prior] +
            (handoffID.map { [$0.uuidString] } ?? [])
    }

    package func matches(_ plan: PersonalPlan) -> Bool {
        plan.permits(action) && controller == plan.identity.pins.controller && prior == plan.stamp
    }

    package func matchesController(at app: URL) -> Bool {
        var record = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        var path = [UInt8](repeating: 0, count: 4096)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &record, size) == size,
              record.pbi_uid == uid, record.pbi_ruid == uid,
              proc_pidpath(pid, &path, UInt32(path.count)) > 0,
              String(decoding: path.prefix { $0 != 0 }, as: UTF8.self) ==
                app.appendingPathComponent("Contents/MacOS/DeskBlend").path
        else { return false }
        var guest: SecCode?
        let attributes = [kSecGuestAttributePid as String: NSNumber(value: pid)]
        guard SecCodeCopyGuestWithAttributes(nil, attributes as CFDictionary, [], &guest) == errSecSuccess,
              let guest else { return false }
        return Self.matches(guest, identifier: LoginRole.controller.identifier, hash: controller)
    }

    static func installerMatches(audit: Data, identity: PersonalIdentity) -> Bool {
        // The verified tool is running from a root-private directory. Bind the
        // requirement to the kernel's live code and socket peer, not a PID lookup.
        var guest: SecCode?
        let attributes: [String: Any] = [kSecGuestAttributeAudit as String: audit,
                                         kSecGuestAttributeDynamicCode as String: true]
        guard SecCodeCopyGuestWithAttributes(nil, attributes as CFDictionary, [], &guest) == errSecSuccess,
              let guest else { return false }
        return matches(guest, identifier: LoginSigning.setupIdentifier, hash: identity.tool)
    }

    package static func runningToolMatches(_ identity: PersonalIdentity) -> Bool {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return false }
        return matches(code, identifier: LoginSigning.setupIdentifier, hash: identity.tool)
    }

    private static func hex(_ text: String, count: Int) -> Bool {
        text.utf8.count == count && text.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private static func matches(_ code: SecCode, identifier: String, hash: String) -> Bool {
        guard hex(hash, count: 40) else { return false }
        let rule = "identifier \"\(identifier)\" and cdhash H\"\(hash)\" and !(entitlement[\"com.apple.security.get-task-allow\"] exists)"
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess, let requirement else {
            return false
        }
        return SecCodeCheckValidity(code, [], requirement) == errSecSuccess
    }
}

/// A bounded value travels over a private pipe and through the system dialog.
/// Do not display arbitrary stderr or pass an exception through to the UI.
package enum PersonalReply: Codable, Sendable, Equatable {
    case success(SetupResult)
    case failure(SetupError)
    case diagnostic(UpgradeFailure)

    package var encoded: String {
        (try? JSONEncoder().encode(self).base64EncodedString()) ?? ""
    }
    package static func decode(_ line: String) -> Self {
        guard line.utf8.count <= 2048, let data = Data(base64Encoded: line),
              let reply = try? JSONDecoder().decode(Self.self, from: data) else { return .failure(.interrupted) }
        return reply
    }
    package func value() throws -> SetupResult {
        switch self {
        case .success(let result): return result
        case .failure(let error): throw error
        case .diagnostic(let failure): throw failure
        }
    }
}
