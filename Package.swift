// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "DeskBlend",
    defaultLocalization: "zh-Hans",
    platforms: [.macOS("27.0")],
    products: [
        .executable(name: "DeskBlend", targets: ["DeskBlend"]),
        .executable(name: "DeskBlendService", targets: ["DeskBlendService"]),
        .executable(name: "DeskBlendLogin", targets: ["DeskBlendLogin"]),
        .executable(name: "DeskBlendSetup", targets: ["DeskBlendSetup"])
    ],
    targets: [
        .target(name: "AudioBridge", linkerSettings: [
            .linkedFramework("AudioToolbox"), .linkedFramework("CoreAudio")
        ]),
        .target(name: "GestureBridge", linkerSettings: [
            .linkedFramework("IOKit"), .linkedFramework("Carbon"),
            .linkedFramework("CoreGraphics")
        ]),
        .target(name: "SystemKeychain", linkerSettings: [.linkedFramework("Security")]),
        .target(name: "LoginKit"),
        .target(name: "PersonalSetupKit", dependencies: ["LoginKit"]),
        .executableTarget(name: "DeskBlendSetup", dependencies: ["PersonalSetupKit", "LoginKit", "SystemKeychain"]),
        .executableTarget(name: "DeskBlendService", dependencies: ["LoginKit", "SystemKeychain"]),
        .executableTarget(name: "DeskBlendLogin", dependencies: ["LoginKit"]),
        .executableTarget(name: "DeskBlend", dependencies: ["AudioBridge", "GestureBridge", "LoginKit", "PersonalSetupKit"],
                          linkerSettings: [.linkedFramework("IOKit"), .linkedFramework("CoreGraphics")]),
        .testTarget(name: "DeskBlendTests", dependencies: ["AudioBridge", "DeskBlend", "DeskBlendLogin", "LoginKit", "PersonalSetupKit"],
                    resources: [.copy("Fixtures/PersonalJobs-121-124")])
    ],
    swiftLanguageModes: [.v6]
)
