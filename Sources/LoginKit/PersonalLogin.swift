import Darwin
import Foundation

/// A CDHash is the identity of one build. No path, predicate or command is
/// taken from the receipt. Only the administrator's installer writes this file.
package struct PersonalPins: Codable, Equatable, Sendable {
    package let controller: String
    package let daemon: String
    package let agent: String
    // Legacy personal daemons were ad hoc signed, even in signed ZIPs.
    package let daemonSigner: String?
    // Earlier releases signed only the controller and daemon with the certificate.
    package let agentSigner: String?

    package init(controller: String, daemon: String, agent: String, daemonSigner: String? = nil,
                 agentSigner: String? = nil) {
        self.controller = controller
        self.daemon = daemon
        self.agent = agent
        self.daemonSigner = daemonSigner
        self.agentSigner = agentSigner
    }
    package subscript(role: LoginRole) -> String {
        switch role {
        case .controller: controller
        case .daemon: daemon
        case .agent: agent
        }
    }
    package var valid: Bool {
        let hashes = Set([controller, daemon, agent])
        func hex(_ text: String, length: Int) -> Bool {
            text.utf8.count == length && text.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
        }
        if let daemonSigner, !hex(daemonSigner, length: 64) { return false }
        if let agentSigner, agentSigner != daemonSigner { return false }
        return hashes.count == 3 && hashes.allSatisfy { hex($0, length: 40) }
    }
}

package enum LoginPolicy: Equatable, Sendable {
    case developer(String)
    case personal(PersonalPins)

    package var serviceName: String {
        switch self {
        case .developer: LoginRPC.name
        case .personal: PersonalPaths.serviceName
        }
    }
    package func requirement(for role: LoginRole) -> String? {
        switch self {
        case .developer(let team): return LoginSigning.requirement(for: role, team: team)
        case .personal(let pins):
            guard pins.valid else { return nil }
            return "identifier \"\(role.identifier)\" and cdhash H\"\(pins[role])\" " +
                "and !(entitlement[\"com.apple.security.get-task-allow\"] exists)"
        }
    }
    package var current: Bool {
        switch self {
        case .developer: true
        case .personal(let pins): PersonalPaths.system.loadPins() == pins && PersonalPaths.system.matchesJobs()
        }
    }
}

package struct PersonalPaths: Sendable {
    package static let system = Self(root: URL(fileURLWithPath: "/"), owner: 0)
    package static let serviceName = "local.deskblend.DeskBlend.Personal.Service"
    package static let agentName = "local.deskblend.DeskBlend.Personal.Login"
    package static let keychainService = serviceName + ".v1"
    package static let account = "AuthorizedLoginAgent"
    package let root: URL
    package let owner: uid_t

    // Only isolated installer tests use a different root. All processes that
    // participate in XPC unconditionally use .system.
    package init(root: URL, owner: uid_t) {
        self.root = root
        self.owner = owner
    }

    package var support: URL { root.appendingPathComponent("Library/Application Support") }
    package var directory: URL { support.appendingPathComponent("DeskBlend Personal") }
    package var receipt: URL { directory.appendingPathComponent("Identity.json") }
    package var daemonPlist: URL { root.appendingPathComponent("Library/LaunchDaemons/\(Self.serviceName).plist") }
    package var agentPlist: URL { root.appendingPathComponent("Library/LaunchAgents/\(Self.agentName).plist") }
    package var controller: URL { root.appendingPathComponent("Applications/DeskBlend.app") }
    package var agent: URL { directory.appendingPathComponent("DeskBlendLogin.app") }
    package var daemon: URL { directory.appendingPathComponent("DeskBlendService") }

    package func executable(_ role: LoginRole) -> URL {
        switch role {
        case .controller: controller.appendingPathComponent("Contents/MacOS/DeskBlend")
        case .agent: agent.appendingPathComponent("Contents/MacOS/DeskBlendLogin")
        case .daemon: daemon
        }
    }

    /// Both plists are generated from constants. BundleProgram is only valid
    /// for SMAppService. The login agent is never loaded in a user's Aqua session.
    package static func job(_ role: LoginRole) throws -> Data {
        var fields: [String: Any] = ["ProgramArguments": [system.executable(role).path]]
        switch role {
        case .agent:
            fields["Label"] = agentName
            fields["ProcessType"] = "Interactive"
            fields["LimitLoadToSessionType"] = "LoginWindow"
            fields["RunAtLoad"] = true
        case .daemon:
            fields["Label"] = serviceName
            fields["ProcessType"] = "Background"
            fields["MachServices"] = [serviceName: true]
        case .controller: throw CocoaError(.fileWriteInvalidFileName)
        }
        return try PropertyListSerialization.data(fromPropertyList: fields, format: .xml, options: 0)
    }

    private func trusted(_ metadata: stat, directory: Bool) -> Bool {
        let expected = directory ? S_IFDIR : S_IFREG
        return metadata.st_mode & S_IFMT == expected && metadata.st_uid == owner
            && metadata.st_mode & 0o7022 == 0 && (directory || metadata.st_nlink == 1)
    }

    private func protectedDescriptor(_ url: URL, directory: Bool) -> Int32? {
        // On macOS an ACL can grant writes even when the POSIX mode is 0644.
        // A component with extra grants is not part of this install format.
        let flags = O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK
        let fd = open(url.path, directory ? flags | O_DIRECTORY : flags)
        guard fd >= 0 else { return nil }
        var info = stat()
        guard fstat(fd, &info) == 0, trusted(info, directory: directory), protectedACL(fd) else {
            close(fd)
            return nil
        }
        return fd
    }

    private func protectedACL(_ fd: Int32) -> Bool {
        guard let list = acl_get_fd_np(fd, ACL_TYPE_EXTENDED) else { return errno == ENOENT }
        defer { acl_free(UnsafeMutableRawPointer(list)) }
        var entry: acl_entry_t?
        var index = Int32(ACL_FIRST_ENTRY.rawValue)
        while acl_get_entry(list, index, &entry) == 0 {
            var tag = ACL_EXTENDED_ALLOW
            guard let entry, acl_get_tag_type(entry, &tag) == 0, tag == ACL_EXTENDED_DENY else { return false }
            index = Int32(ACL_NEXT_ENTRY.rawValue)
        }
        return true
    }

    package func safeDirectory(_ url: URL) -> Bool {
        guard let fd = protectedDescriptor(url, directory: true) else { return false }
        close(fd)
        return true
    }

    package func safeFile(_ url: URL) -> Bool {
        guard let fd = protectedDescriptor(url, directory: false) else { return false }
        close(fd)
        return true
    }

    package func matchesComponents(_ pins: PersonalPins) -> Bool {
        let contents = agent.appendingPathComponent("Contents")
        return safeDirectory(directory) && safeDirectory(agent) && safeDirectory(contents)
            && safeDirectory(contents.appendingPathComponent("MacOS"))
            && safeDirectory(contents.appendingPathComponent("_CodeSignature"))
            && safeFile(daemon) && safeFile(executable(.agent))
            && safeFile(contents.appendingPathComponent("Info.plist"))
            && safeFile(contents.appendingPathComponent("_CodeSignature/CodeResources"))
            && LoginSigning.personalPin(daemon, role: .daemon, controllerSigner: pins.daemonSigner) == pins.daemon
            && LoginSigning.personalPin(agent, role: .agent, controllerSigner: pins.agentSigner) == pins.agent
    }

    package func protectedFile(_ url: URL, limit: Int = 4096) -> Data? {
        guard let fd = protectedDescriptor(url, directory: false) else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_size > 0, info.st_size <= limit else { return nil }
        var bytes = Data(count: Int(info.st_size))
        let count = bytes.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
        guard count == info.st_size else { return nil }
        return bytes
    }

    package func loadPins() -> PersonalPins? {
        guard safeDirectory(root.appendingPathComponent("Library")), safeDirectory(support), safeDirectory(directory),
              let bytes = protectedFile(receipt, limit: 1024),
              let pins = try? JSONDecoder().decode(PersonalPins.self, from: bytes), pins.valid else { return nil }
        return pins
    }

    package func matchesJobs() -> Bool {
        guard safeDirectory(agentPlist.deletingLastPathComponent()), safeDirectory(daemonPlist.deletingLastPathComponent()),
              let agentJob = try? Self.job(.agent), let daemonJob = try? Self.job(.daemon) else { return false }
        return protectedFile(agentPlist) == agentJob && protectedFile(daemonPlist) == daemonJob
    }
}
