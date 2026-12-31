import CryptoKit
import Foundation
import LoginKit

package enum PersonalAction: String, CaseIterable, Sendable, Identifiable {
    case install, upgrade, repair, uninstall
    package var id: String { rawValue }
}

package struct InstalledPersonalService: Equatable, Sendable {
    package let pins: PersonalPins
    package let version: String
    package let build: Int
    package let complete: Bool
}

/// A confirmation applies to exactly one verified app and the installation
/// the administrator saw. Only a digest of the prior state crosses the prompt.
package struct PersonalPlan: Equatable, Sendable {
    package let identity: PersonalIdentity
    package let installed: InstalledPersonalService?

    package var primary: PersonalAction? {
        guard let installed else { return .install }
        if installed.build < identity.build { return .upgrade }
        if !installed.complete || installed.pins != identity.pins { return .repair }
        return nil
    }
    package var stamp: String {
        let state = installed.map { value in
            value.pins.controller + value.pins.daemon + value.pins.agent +
                (value.pins.daemonSigner ?? "") + (value.pins.agentSigner ?? "") + (value.complete ? "+" : "-")
        } ?? "missing"
        return SHA256.hash(data: Data(state.utf8)).map { String(format: "%02x", $0) }.joined()
    }
    package func permits(_ action: PersonalAction) -> Bool {
        action == primary || (installed != nil && action == .uninstall) || (primary == nil && action == .repair)
    }
}

#if DEBUG
/// Isolated renderer only. Deliberately invalid signing identities cannot pass installation.
package enum PersonalPlanPreview {
    package static func make(_ action: PersonalAction? = nil) -> PersonalPlan {
        let pins = PersonalPins(controller: "", daemon: "", agent: "")
        let identity = PersonalIdentity(pins: pins, tool: "", version: "1.2.15", build: 20, minimum: "27.0",
                                        controllerSigner: nil)
        let previous = action == .upgrade
        let installed = InstalledPersonalService(pins: pins, version: previous ? "1.2.14" : identity.version,
                                                 build: previous ? 19 : identity.build, complete: action != .repair)
        return PersonalPlan(identity: identity, installed: action == .install ? nil : installed)
    }
}
#endif

/// Read-only inventory shared by the desktop and the privileged transaction.
/// Inspect the old, signed receiver independently of the new app's CDHash.
package struct PersonalInventory {
    let paths: PersonalPaths
    private let fm = FileManager.default
    package init(paths: PersonalPaths) { self.paths = paths }

    func checkFormal() throws {
        let formal = paths.root.appendingPathComponent(String(LoginRPC.agentPlist.dropFirst()))
        let oldAgent = paths.root.appendingPathComponent(String(LoginRPC.agent.dropFirst()))
        if try exists(formal) || exists(oldAgent) { throw SetupError.conflict }
    }

    package func plan(for identity: PersonalIdentity) throws -> PersonalPlan {
        if try exists(paths.support.appendingPathComponent(".DeskBlend-Personal.transaction")) { throw SetupError.busy }
        try checkFormal()
        let installed = try inspect()
        guard (installed?.build ?? 0) <= identity.build else { throw SetupError.newer }
        return PersonalPlan(identity: identity, installed: installed)
    }

    func exists(_ url: URL) throws -> Bool {
        var info = stat()
        if lstat(url.path, &info) == 0 { return true }
        guard errno == ENOENT else { throw SetupError.ownership }
        return false
    }

    func checkParents() throws {
        for url in [paths.root.appendingPathComponent("Library"), paths.support,
                    paths.daemonPlist.deletingLastPathComponent(), paths.agentPlist.deletingLastPathComponent()] {
            guard paths.safeDirectory(url) else { throw SetupError.ownership }
        }
    }

    private func checkContents() throws {
        // Never recursively replace an unrecognized tree, even during removal.
        let directories = Set(PersonalPayload.directories)
        let files = Set(PersonalPayload.files)
        for folder in [""] + PersonalPayload.directories {
            let url = paths.directory.appendingPathComponent(folder)
            guard paths.safeDirectory(url) else { throw SetupError.ownership }
            for child in try fm.contentsOfDirectory(atPath: url.path) {
                let name = folder.isEmpty ? child : folder + "/" + child
                if directories.contains(name) { continue }
                guard files.contains(name) else { throw SetupError.conflict }
                guard paths.safeFile(url.appendingPathComponent(child)) else { throw SetupError.ownership }
            }
        }
    }

    package func inspect() throws -> InstalledPersonalService? {
        try checkParents()
        let hasDaemon = try exists(paths.daemonPlist)
        let hasAgent = try exists(paths.agentPlist)
        guard try exists(paths.directory) else {
            guard !hasDaemon, !hasAgent else { throw SetupError.conflict }
            return nil
        }
        try checkContents()
        guard let pins = paths.loadPins(), paths.matchesComponents(pins) else { throw SetupError.package }
        if hasDaemon, paths.protectedFile(paths.daemonPlist) != (try PersonalPaths.job(.daemon)) { throw SetupError.conflict }
        if hasAgent, paths.protectedFile(paths.agentPlist) != (try PersonalPaths.job(.agent)) { throw SetupError.conflict }
        let info = paths.agent.appendingPathComponent("Contents/Info.plist")
        guard let data = paths.protectedFile(info, limit: 65536),
              let dictionary = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let version = dictionary["CFBundleShortVersionString"] as? String, !version.isEmpty,
              let revision = dictionary["CFBundleVersion"] as? String, let build = Int(revision), build > 0
        else { throw SetupError.package }
        return InstalledPersonalService(pins: pins, version: version, build: build, complete: hasDaemon && hasAgent)
    }
}
