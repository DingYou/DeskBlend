import Foundation
import LoginKit
import PersonalSetupKit
import Security

/// Set up only the fixed DeskBlend system job. launchd itself starts the
/// LoginWindow agent on the next login screen, never in the current desktop.
struct SystemJobs: SetupSystem {
    private let target = "system/" + PersonalPaths.serviceName

    private func control(_ arguments: [String]) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = arguments
        process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        process.currentDirectoryURL = URL(fileURLWithPath: "/")
        process.standardOutput = FileHandle.nullDevice
        if arguments.first == "print" { process.standardError = FileHandle.nullDevice }
        try process.run()
        process.waitUntilExit()
        guard process.terminationReason == .exit else { throw SetupError.system }
        return process.terminationStatus
    }
    func loaded() throws -> Bool {
        switch try control(["print", target]) {
        case 0: return true
        case 113: return false // no such service in the system domain
        default: throw SetupError.system
        }
    }
    func stop() throws {
        guard try control(["bootout", target]) == 0 else { throw SetupError.system }
        for _ in 0..<50 {
            if try !loaded() { return }
            Thread.sleep(forTimeInterval: 0.1)
        }
        throw SetupError.system
    }
    func start() throws {
        guard try control(["bootstrap", "system", PersonalPaths.system.daemonPlist.path]) == 0 else {
            throw SetupError.system
        }
    }

    private func loginItem() throws -> [String: Any] {
        var keychain: SecKeychain?
        let status = SecKeychainOpen("/Library/Keychains/System.keychain", &keychain)
        guard status == errSecSuccess, let keychain else { throw UpgradeFailure(.open, status: status) }
        return [
            kSecClass as String: kSecClassGenericPassword,
            kSecMatchSearchList as String: [keychain],
            kSecAttrAccount as String: PersonalPaths.account,
            kSecAttrService as String: PersonalPaths.keychainService
        ]
    }

    func retire() throws {
        let result = SecItemDelete(try loginItem() as CFDictionary)
        guard result == errSecSuccess || result == errSecItemNotFound else {
            throw UpgradeFailure(.delete, status: result)
        }
    }

    // Upgrades retain the fixed keychain record after the old service has
    // stopped. Uninstall and explicit revoke still use retire().
    func verifyStopped() throws {
        guard try !loaded() else { throw UpgradeFailure(.verify) }
    }
}
