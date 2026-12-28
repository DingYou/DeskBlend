import Foundation
import Testing
@testable import LoginKit

struct AudioSigningTests {
    @Test func onlyTheDesktopAppMayHaveTheSingleBooleanMicrophoneEntitlement() {
        let audio = "com.apple.security.device.audio-input"
        let identifiers = LoginRole.allCases.map(\.identifier) + [LoginSigning.setupIdentifier]
        for id in identifiers {
            #expect(LoginSigning.allowedEntitlements(nil, identifier: id))
            #expect(LoginSigning.allowedEntitlements([String: Bool](), identifier: id))
            let expected = id == LoginRole.controller.identifier
            #expect(LoginSigning.allowedEntitlements([audio: true], identifier: id) == expected)
            #expect(!LoginSigning.allowedEntitlements([audio: 1], identifier: id))
            #expect(!LoginSigning.allowedEntitlements([audio: "true"], identifier: id))
            #expect(!LoginSigning.allowedEntitlements([audio: false], identifier: id))
            #expect(!LoginSigning.allowedEntitlements([audio: true, "com.apple.security.get-task-allow": true],
                                                       identifier: id))
            #expect(!LoginSigning.allowedEntitlements(["com.apple.security.app-sandbox": true], identifier: id))
            #expect(!LoginSigning.allowedEntitlements("bad", identifier: id))
        }
    }
}
