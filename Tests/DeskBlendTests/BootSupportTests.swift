import AppKit
import Foundation
import LoginKit
import Network
import Testing
@testable import DeskBlend

@Suite @MainActor struct BootSupportTests {
    private let pin = String(repeating: "a", count: 64)

    @Test func strictReadOnlyStatusCheck() async {
        let ok = BootStatus.parse(fileVault: "FileVault is On.\n", authRestart: "true\n", sshLoaded: true)
        #expect(ok.canRestart && ok.sshLoaded)
        for line in [nil, "", "FileVault is Off.", "FileVault is On.\nEncryption in progress", "error"] {
            #expect(!BootStatus.parse(fileVault: line, authRestart: "true", sshLoaded: false).canRestart)
        }
        #expect(!BootStatus.parse(fileVault: "FileVault is On.", authRestart: "false", sshLoaded: false).canRestart)
        let local = await BootStatus.read()
        print("Read-only FileVault check · \(local.volume.rawValue) · restart eligible \(local.canRestart) · SSH loaded \(local.sshLoaded)")
    }

    @Test func commandResourceIsFixedLocalAndUnmodified() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Resources/AuthorizedRestart.command")
        let bytes = try Data(contentsOf: file)
        #expect(BootSupport.verifiedScript(bytes))
        #expect(!BootSupport.verifiedScript(bytes + Data([0x20])))
        let text = String(decoding: bytes, as: UTF8.self)
        #expect(text.contains("DeskBlend · 仅本次授权重启"))
        #expect(text.contains("/usr/bin/sudo -k -- /usr/bin/fdesetup authrestart"))
        #expect(!text.contains("-inputplist") && !text.contains("osascript") && !text.contains("eval "))
    }

    @Test func numericAddressAndAccountOnly() throws {
        let contact = try #require(BootContact(host: .init("192.168.1.8"), route: .init(kind: .wifi, name: "en0"), peer: pin))
        #expect(contact.url(account: "diyo")?.absoluteString == "ssh://diyo@192.168.1.8")
        #expect(contact.url(account: "")?.absoluteString == "ssh://192.168.1.8")
        #expect(contact.current(peer: pin, mode: .lan) && !contact.current(peer: pin, mode: .direct))
        #expect(!contact.current(peer: String(repeating: "e", count: 64), mode: .auto))
        #expect(!contact.current(peer: pin, mode: .auto, now: Date().addingTimeInterval(86400 * 16)))
        let v6 = try #require(BootContact(host: .init("fe80::aabb"), route: .init(kind: .ethernet, name: "en8"), peer: pin))
        #expect(v6.url(account: "alice")?.absoluteString == "ssh://alice@[fe80::aabb%25en8]")
        for bad in ["-K", "a:b", "a b", "alice@1.2.3.4", "x\n", "x;whoami", "/test", String(repeating: "a", count: 100)] {
            #expect(contact.url(account: bad) == nil)
        }
        for address in ["localhost", "arbitrary.invalid", "127.0.0.1", "0.0.0.0", "::1", "::", "ff02::1", "224.0.0.1"] {
            #expect(BootContact(host: .init(address), route: .init(kind: .ethernet, name: "en0"), peer: pin) == nil)
        }
        for kind in [LinkKind.usb, .thunderbolt, .loopback] {
            #expect(BootContact(host: .init("192.168.1.2"), route: .init(kind: kind, name: "en1"), peer: pin) == nil)
        }
    }

    @Test func restartRequiresFreshStatusTrustedScriptAndLocalConsent() async throws {
        let f = try PairFixture()
        defer { f.stop() }
        let boot = BootSupport(links: f.a)
        let original = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Resources/AuthorizedRestart.command")
        var allowed = true
        var launches = 0
        boot.allowed = { allowed }
        boot.inspect = { BootStatus(volume: .on, supported: true, sshLoaded: false) }
        boot.openTerminal = { target in
            #expect(target == original)
            launches += 1
        }
        boot.script = { original }
        await boot.restart(confirmed: false)
        #expect(launches == 0)
        allowed = false
        await boot.restart(confirmed: true)
        #expect(launches == 0)
        allowed = true
        boot.inspect = { BootStatus(volume: .off, supported: true, sshLoaded: true) }
        await boot.restart(confirmed: true)
        #expect(launches == 0)
        boot.inspect = { BootStatus(volume: .on, supported: true, sshLoaded: true) }
        boot.script = { nil }
        await boot.restart(confirmed: true)
        #expect(launches == 0 && boot.feedback != nil)
        boot.script = { original }
        await boot.restart(confirmed: true)
        #expect(launches == 1 && !boot.busy)
        boot.openTerminal = { _ in throw CocoaError(.fileNoSuchFile) }
        await boot.restart(confirmed: true)
        #expect(boot.feedback?.contains("未能打开") == true && !boot.busy)
    }

    @Test func terminalHandoffRequiresConsentFromTheCurrentDesktopSession() async throws {
        let f = try PairFixture()
        defer { f.stop() }
        let boot = BootSupport(links: f.a)
        var permitted = false
        var requests = 0
        var stopped = 0
        boot.allowed = { permitted }
        boot.prepare = { stopped += 1 }
        boot.openTerminal = { _ in requests += 1 }
        try await f.connect()
        try await f.pair()
        let id = try #require(f.a.trusted?.pin)
        let address = try #require(BootContact(host: .init("192.168.9.18"), route: .init(kind: .wifi, name: "en0"), peer: id))
        f.a.updateAccess { $0.bootContact = address }
        await boot.connect(to: address, account: "test", confirmed: true)
        #expect(requests == 0 && stopped == 0)
        permitted = true
        await boot.connect(to: address, account: "test", confirmed: false)
        await boot.connect(to: address, account: "-invalid", confirmed: true)
        #expect(requests == 0 && stopped == 0)
        await boot.connect(to: address, account: "test", confirmed: true)
        #expect(requests == 1 && stopped == 1)
        let session = SetupControl.remote(UUID(), id, .auto)
        boot.control = { session }
        await boot.connect(to: address, account: "test", confirmed: true, source: .remote(UUID(), id, .auto))
        await boot.connect(to: address, account: "test", confirmed: true)
        #expect(requests == 1)
        await boot.connect(to: address, account: "test", confirmed: true, source: session)
        #expect(requests == 2)
        f.a.forget()
        await boot.connect(to: address, account: "test", confirmed: true, source: session)
        #expect(requests == 2 && boot.saved == nil)
    }
}
