import Foundation
import LoginKit

/// The setup tool is signed first and then sealed into the controller bundle.
/// The receipt for the running service remains the same three-role v1 format.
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
              let tool = LoginSigning.setupPin(helper),
              let data = try? Data(contentsOf: app.appendingPathComponent("Contents/Info.plist")),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              info["DeskBlendControllerSigner"] == nil || info["DeskBlendControllerSigner"] is String,
              let main = LoginSigning.personalPin(app, role: .controller,
                                                  controllerSigner: info["DeskBlendControllerSigner"] as? String),
              info["DeskBlendPersonal"] as? Bool == true, info["DeskBlendSetupPin"] as? String == tool,
              info["CFBundleIdentifier"] as? String == LoginRole.controller.identifier,
              info["CFBundleExecutable"] as? String == "DeskBlend",
              let daemon = info["DeskBlendDaemonPin"] as? String,
              let agent = info["DeskBlendAgentPin"] as? String,
              let version = info["CFBundleShortVersionString"] as? String, !version.isEmpty,
              let revision = info["CFBundleVersion"] as? String, let build = Int(revision), build > 0,
              let minimum = info["LSMinimumSystemVersion"] as? String, !minimum.isEmpty else {
            throw SetupError.package
        }
        let pins = PersonalPins(controller: main, daemon: daemon, agent: agent)
        guard pins.valid, ![main, daemon, agent].contains(tool) else { throw SetupError.package }
        return Self(pins: pins, tool: tool, version: version, build: build, minimum: minimum,
                    controllerSigner: info["DeskBlendControllerSigner"] as? String)
    }
}
