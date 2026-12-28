import AppKit
import Testing
@testable import DeskBlend

@Suite @MainActor struct AudioAppTests {
    @Test func audioHasItsOwnSettingsPage() {
        #expect(Page.allCases.contains { $0.rawValue == "音频共享" })
    }

    @Test func localConsentIsBoundToThePairAndEmergencyStopReallyStopsAudio() async throws {
        let pair = try PairFixture()
        let domain = "deskblend.audio.app.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: domain))
        let board = NSPasteboard.withUniqueName()
        let hardware = StubAudioHardware(), peerHardware = StubAudioHardware()
        hardware.devices = [.init(uid: "local", name: "MacBook Pro", kind: .builtIn, side: .output)]
        peerHardware.devices = [.init(uid: "pods", name: "AirPods Pro", kind: .bluetooth, side: .input)]
        let app = AppModel(defaults: defaults, connections: pair.a, board: board,
                           readPermissions: { .init(listen: false, post: false, targets: false, secure: false) },
                           secureInput: { false }, audioHardware: hardware)
        let peer = AudioSharing(links: pair.b, defaults: defaults, hardware: peerHardware)
        app.access.console = { .desktop }
        defer {
            app.terminate()
            peer.terminate()
            pair.stop()
            board.releaseGlobally()
            defaults.removePersistentDomain(forName: domain)
        }
        try await pair.connect()
        try await pair.pair()
        for audio in [app.audio, peer] {
            audio.setEnabled(.input, true)
            audio.setEnabled(.output, true)
        }
        peer.allowLocalMicrophone(true)
        try await eventually { hardware.work.playback != nil && peerHardware.work.system != nil }
        #expect(!app.sharing && app.exchangeChoice == .off)
        app.audio.setMuted(true)
        app.audio.setVolume(0.4)
        app.reportedLock(true)
        try await eventually { hardware.work == AudioWork() && peerHardware.work.system == nil }
        app.reportedLock(false)
        try await eventually { peerHardware.work.system != nil }
        #expect(app.audio.muted && hardware.work.playback?.volume == 0.4)
        app.stopAllSharing()
        try await eventually { hardware.work == AudioWork() && peerHardware.work.system == nil }
        app.audio.loadChoice()
        #expect(!app.audio.anyEnabled)
        app.audio.setEnabled(.input, true)
        app.audio.allowLocalMicrophone(true)
        try await eventually { hardware.work.publishMicrophone }
        app.forget()
        #expect(!app.audio.anyEnabled && !app.audio.allowsLocalMicrophone && !app.audio.muted)
        #expect(hardware.work == .init())
        #expect(defaults.data(forKey: "audio.v1." + pair.idA.pin) == nil)
    }

    @Test func latePermissionCannotEnableNewConsentAfterDisconnectOrDisable() async throws {
        let f = try AudioDesks()
        defer { f.close() }
        try await f.start()
        f.a.setEnabled(.input, true)
        f.a.requestMicrophone { false }
        try await eventually { f.a.permissionDenied }
        #expect(!f.a.allowsLocalMicrophone)
        var pending: CheckedContinuation<Bool, Never>?
        f.a.requestMicrophone { await withCheckedContinuation { pending = $0 } }
        try await eventually { pending != nil }
        f.a.setEnabled(.input, false)
        f.a.setEnabled(.input, true)
        pending?.resume(returning: true)
        await Task.yield()
        #expect(!f.a.permissionPending && !f.a.allowsLocalMicrophone)
    }
}
