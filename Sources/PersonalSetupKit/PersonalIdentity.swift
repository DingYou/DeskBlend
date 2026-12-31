import Foundation
import LoginKit

/// The setup tool is signed first and then sealed into the controller bundle.
/// Older signed apps can have an ad hoc daemon, or an ad hoc installer and agent.
package struct PersonalIdentity: Equatable, Sendable {
    package let pins: PersonalPins
    package let tool: String
    package let version: String
    package let build: Int
    package let minimum: String
    package let controllerSigner: String?

    package static func helper(in app: URL) -> URL {
        app.appendingPathComponent("Contents/Helpers/DeskBlendSetup")
    }

    package static func read(_ app: URL) throws -> Self {
        let helper = helper(in: app)
        guard helper.resolvingSymlinksInPath().path == helper.standardizedFileURL.path,
              FileManager.default.isExecutableFile(atPath: helper.path),
              let data = try? Data(contentsOf: app.appendingPathComponent("Contents/Info.plist")),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              info["DeskBlendControllerSigner"] == nil || info["DeskBlendControllerSigner"] is String,
              let main = LoginSigning.personalPin(app, role: .controller,
                                                  controllerSigner: info["DeskBlendControllerSigner"] as? String),
              info["DeskBlendPersonal"] as? Bool == true,
              info["CFBundleIdentifier"] as? String == LoginRole.controller.identifier,
              info["CFBundleExecutable"] as? String == "DeskBlend",
              let daemon = info["DeskBlendDaemonPin"] as? String,
              let agent = info["DeskBlendAgentPin"] as? String,
              let version = info["CFBundleShortVersionString"] as? String, !version.isEmpty,
              let revision = info["CFBundleVersion"] as? String, let build = Int(revision), build > 0,
              let minimum = info["LSMinimumSystemVersion"] as? String, !minimum.isEmpty else {
            throw SetupError.package
        }
        // The signed Info.plist declares which generation of the package we
        // are reading. Never retry a failed certificate check as ad hoc.
        let controllerSigner = info["DeskBlendControllerSigner"] as? String
        func signer(_ key: String) throws -> String? {
            guard let value = info[key] else { return nil }
            guard let digest = value as? String, digest == controllerSigner else { throw SetupError.package }
            return digest
        }
        let pins = try PersonalPins(controller: main, daemon: daemon, agent: agent,
                                    daemonSigner: signer("DeskBlendDaemonSigner"), agentSigner: signer("DeskBlendAgentSigner"))
        let setupSigner = try signer("DeskBlendSetupSigner")
        guard pins.valid, setupSigner == pins.agentSigner,
              let tool = LoginSigning.setupPin(helper, controllerSigner: setupSigner),
              info["DeskBlendSetupPin"] as? String == tool, ![main, daemon, agent].contains(tool) else {
            throw SetupError.package
        }
        return Self(pins: pins, tool: tool, version: version, build: build, minimum: minimum,
                    controllerSigner: controllerSigner)
    }
}
