import CryptoKit
import Foundation
import Security

package enum LoginRole: CaseIterable, Sendable {
    case controller, daemon, agent
    package var identifier: String {
        switch self {
        case .controller: "local.deskblend.DeskBlend"
        case .daemon: "local.deskblend.DeskBlend.Service"
        case .agent: "local.deskblend.DeskBlend.Login"
        }
    }
}

package enum LoginSigning {
    /// All components can share a certificate. Role identifiers and exact
    /// per-build pins remain distinct, including during a legacy upgrade.
    package static func personalPin(_ url: URL, role: LoginRole, controllerSigner: String? = nil) -> String? {
        personalPin(url, identifier: role.identifier, controllerSigner: controllerSigner)
    }

    // The installer has its own signing identity. Never give it an XPC role.
    package static let setupIdentifier = "local.deskblend.DeskBlend.Setup"

    package static func setupPin(_ url: URL, controllerSigner: String? = nil) -> String? {
        personalPin(url, identifier: setupIdentifier, controllerSigner: controllerSigner)
    }

    private static func personalPin(_ url: URL, identifier: String, controllerSigner: String? = nil) -> String? {
        var file: SecStaticCode?
        var info: CFDictionary?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &file) == errSecSuccess, let file,
              SecStaticCodeCheckValidity(file, SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures),
                                         nil) == errSecSuccess,
              SecCodeCopySigningInformation(file, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let record = info as? [String: Any],
              record[kSecCodeInfoIdentifier as String] as? String == identifier,
              record[kSecCodeInfoTeamIdentifier as String] == nil,
              let flags = record[kSecCodeInfoFlags as String] as? NSNumber,
              flags.uint32Value & 0x10000 != 0, // hardened runtime
              let hash = record[kSecCodeInfoUnique as String] as? Data, hash.count == 20,
              allowedEntitlements(record[kSecCodeInfoEntitlementsDict as String], identifier: identifier) else { return nil }
        let adHoc = flags.uint32Value & 2 != 0
        if let controllerSigner {
            guard !adHoc,
                  let chain = record[kSecCodeInfoCertificates as String] as? [SecCertificate],
                  chain.count == 1, let leaf = chain.first,
                  SecCertificateCopySubjectSummary(leaf) as String? == "DeskBlend Local Code Signing" else { return nil }
            let digest = SHA256.hash(data: SecCertificateCopyData(leaf) as Data)
            guard digest.map({ String(format: "%02x", $0) }).joined() == controllerSigner else { return nil }
        } else if !adHoc { return nil }
        return hash.map { String(format: "%02x", $0) }.joined()
    }

    static func allowedEntitlements(_ value: Any?, identifier: String) -> Bool {
        guard let value else { return true }
        guard let keys = value as? [String: Any] else { return false }
        if keys.isEmpty { return true } // Older personal builds and all non-desktop components.
        guard identifier == LoginRole.controller.identifier, keys.count == 1,
              let audio = keys["com.apple.security.device.audio-input"] as? NSNumber,
              CFGetTypeID(audio) == CFBooleanGetTypeID() else { return false }
        return audio.boolValue
    }

    package static func policy(for role: LoginRole) -> LoginPolicy? {
        if let team = verifiedTeam(role: role) { return .developer(team) }
        let paths = PersonalPaths.system
        guard Bundle.main.executableURL?.standardizedFileURL.path == paths.executable(role).path,
              let pins = paths.loadPins(), paths.matchesJobs() else { return nil }
        let policy = LoginPolicy.personal(pins)
        var code: SecCode?
        var requirement: SecRequirement?
        guard let rule = policy.requirement(for: role),
              SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess,
              let requirement, SecCodeCheckValidity(code, [], requirement) == errSecSuccess else { return nil }
        return policy
    }

    package static func requirement(for role: LoginRole, team: String) -> String? {
        guard team.utf8.count == 10, team.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) })
        else { return nil }
        return "anchor apple generic and identifier \"\(role.identifier)\" " +
            "and certificate 1[field.1.2.840.113635.100.6.2.6] exists " +
            "and certificate leaf[field.1.2.840.113635.100.6.1.13] exists " +
            "and certificate leaf[subject.OU] = \"\(team)\" " +
            "and !(entitlement[\"com.apple.security.get-task-allow\"] exists)"
    }
    package static func verifies(_ url: URL, role: LoginRole, team: String) -> Bool {
        var file: SecStaticCode?
        var requirement: SecRequirement?
        guard let rule = self.requirement(for: role, team: team),
              SecStaticCodeCreateWithPath(url as CFURL, [], &file) == errSecSuccess, let file,
              SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess,
              let requirement else { return false }
        return SecStaticCodeCheckValidity(file, [], requirement) == errSecSuccess
    }
    package static func verifiedTeam(role: LoginRole) -> String? {
        var code: SecCode?
        var file: SecStaticCode?
        var info: CFDictionary?
        var requirement: SecRequirement?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &file) == errSecSuccess, let file,
              SecCodeCopySigningInformation(file, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let record = info as? [String: Any],
              let team = record[kSecCodeInfoTeamIdentifier as String] as? String,
              let flags = record[kSecCodeInfoFlags as String] as? NSNumber,
              flags.uint32Value & 0x10000 != 0, // kSecCodeSignatureRuntime
              let rule = self.requirement(for: role, team: team),
              SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess,
              let requirement, SecCodeCheckValidity(code, [], requirement) == errSecSuccess else { return nil }
        return team
    }
}
