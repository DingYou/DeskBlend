import Foundation
import Testing
@testable import DeskBlend

@MainActor final class StubAudioHardware: AudioHardware {
    var report: (@MainActor @Sendable (AudioReport) -> Void)?
    private(set) var work = AudioWork()
    var devices: [LocalAudioDevice] = [] { didSet { update() } }
    var reading = false { didSet { update() } }
    var canPlay = true { didSet { update() } }
    var available = true { didSet { update() } }
    var microphoneAuthorized = true { didSet { update() } }
    var microphoneStarts = 0

    func configure(_ work: AudioWork) {
        if self.work.microphone == nil && work.microphone != nil { microphoneStarts += 1 }
        self.work = work
        Task { [weak self] in self?.update() }
    }
    func retry() { update() }
    func terminate() { work = .init() }
    private func update() {
        report?(AudioReport(scanned: work.scan, devices: work.scan ? devices : [], playing: canPlay ? work.playback?.stream.id : nil,
                            capturing: work.system?.id, recording: work.microphone != nil,
                            microphoneAuthorized: microphoneAuthorized, published: work.publishMicrophone && available,
                            reading: work.publishMicrophone && available && reading,
                            outputProblem: canPlay ? nil : "输出设备不可用"))
    }
}

@MainActor final class AudioDesks {
    let pair: PairFixture
    let a: AudioSharing, b: AudioSharing
    let laptop = StubAudioHardware(), mini = StubAudioHardware()
    let domain = "local.deskblend.audio.test.\(UUID())"
    let defaults: UserDefaults
    let builtIn: [LocalAudioDevice] = AudioSide.allCases.map {
        .init(uid: "internal", name: "MacBook Pro", kind: .builtIn, side: $0)
    }
    let pods: [LocalAudioDevice] = AudioSide.allCases.map {
        .init(uid: "wireless", name: "AirPods Pro", kind: .bluetooth, side: $0)
    }

    init() throws {
        pair = try PairFixture()
        defaults = try #require(UserDefaults(suiteName: domain))
        laptop.devices = builtIn
        mini.devices = pods
        a = AudioSharing(links: pair.a, defaults: defaults, hardware: laptop)
        b = AudioSharing(links: pair.b, defaults: defaults, hardware: mini)
    }
    func start() async throws {
        try await pair.connect()
        try await pair.pair()
    }
    func enableInput() {
        for desk in [a, b] {
            desk.setEnabled(.input, true)
            desk.allowLocalMicrophone(true)
        }
    }
    func close() {
        a.terminate()
        b.terminate()
        pair.stop()
        defaults.removePersistentDomain(forName: domain)
    }
}

@Suite @MainActor struct AudioSharingTests {
    @Test func independentConsentForBothDirectionsAndNoGlobalCaptureUntilPlaybackReady() async throws {
        let f = try AudioDesks()
        defer { f.close() }
        f.a.setEnabled(.input, true)
        #expect(!f.a.enabled(.input))
        try await f.start()
        #expect(!f.a.anyEnabled && !f.b.anyEnabled)
        f.a.setEnabled(.output, true)
        f.b.setEnabled(.input, true)
        try await eventually { f.a.peerEnabled(.input) && f.b.peerEnabled(.output) }
        #expect(!f.laptop.work.publishMicrophone && f.mini.work.playback == nil && f.laptop.work.system == nil)
        f.mini.canPlay = false
        f.b.setEnabled(.output, true)
        try await eventually { f.mini.work.playback?.uid == "wireless" }
        #expect(f.laptop.work.system == nil)
        f.mini.canPlay = true
        try await eventually { f.laptop.work.system != nil }
        let marker = Data(repeating: 17, count: AudioSide.output.bytesPerPacket)
        f.laptop.work.system?.push(marker)
        try await eventually { f.mini.work.playback?.stream.pop() == marker }
        f.a.setEnabled(.input, true)
        try await eventually { f.laptop.work.publishMicrophone && f.mini.work.publishMicrophone }
        #expect(f.a.selected(.input) == nil && f.b.selected(.input) == nil)
        f.a.setEnabled(.output, false)
        try await eventually { f.mini.work.playback == nil && f.laptop.work.system == nil }
        #expect(f.laptop.work.publishMicrophone)
        f.b.setEnabled(.input, false)
        try await eventually { !f.laptop.work.publishMicrophone && !f.mini.work.publishMicrophone }
    }

    @Test func microphoneFollowsReadersNotPointerAndMuteSurvivesFallback() async throws {
        let f = try AudioDesks()
        defer { f.close() }
        try await f.start()
        f.enableInput()
        try await eventually { f.a.selected(.input)?.name == "AirPods Pro" && f.mini.work.publishMicrophone }
        #expect(f.laptop.microphoneStarts == 0 && f.mini.microphoneStarts == 0)
        f.laptop.reading = true
        try await eventually { f.mini.work.microphone?.remote != nil && f.laptop.work.virtualInput != nil }
        #expect(f.mini.work.microphone?.uid == "wireless" && f.laptop.work.microphone == nil)
        let marker = Data(repeating: 71, count: AudioSide.input.bytesPerPacket)
        f.mini.work.microphone?.remote?.push(marker)
        try await eventually { f.laptop.work.virtualInput?.pop() == marker }
        f.mini.reading = true
        try await eventually { f.mini.work.microphone?.local != nil }
        #expect(f.mini.work.microphone?.remote != nil)
        f.a.setMuted(true)
        try await eventually { f.mini.work.microphone == nil && f.laptop.work.virtualInput == nil }
        f.mini.devices = []
        try await eventually { f.a.selected(.input)?.name == "MacBook Pro" }
        #expect(f.laptop.work.microphone == nil && f.a.muted)
        f.a.setMuted(false)
        try await eventually { f.laptop.work.microphone?.remote != nil && f.laptop.work.microphone?.local != nil }
        f.mini.devices = f.pods
        try await eventually { f.mini.work.microphone?.remote != nil && f.laptop.work.microphone == nil }
        f.laptop.reading = false
        f.mini.reading = false
        try await eventually { f.mini.work.microphone == nil && f.laptop.work.microphone == nil }
        #expect(f.mini.work.publishMicrophone && f.laptop.work.publishMicrophone)
    }

    @Test func permissionRevocationWithdrawsTheSourceAndDoesNotInterruptOutput() async throws {
        let f = try AudioDesks()
        defer { f.close() }
        f.mini.microphoneAuthorized = false
        try await f.start()
        for desk in [f.a, f.b] {
            desk.setEnabled(.output, true)
            desk.setEnabled(.input, true)
        }
        f.b.allowLocalMicrophone(true)
        f.laptop.reading = true
        try await eventually { f.laptop.work.system != nil && f.laptop.work.publishMicrophone }
        let output = try #require(f.laptop.work.system)
        #expect(f.a.devices(.input).isEmpty && f.mini.work.microphone == nil)
        f.mini.microphoneAuthorized = true
        try await eventually { f.mini.work.microphone?.remote != nil }
        f.mini.microphoneAuthorized = false
        try await eventually { f.a.selected(.input) == nil && f.mini.work.microphone == nil }
        #expect(f.laptop.work.system === output)
        #expect(f.laptop.work.virtualInput == nil && f.laptop.work.publishMicrophone)
    }

    @Test func explicitDevicesReturnAfterReplugAndSurviveRestartOnlyForTheOriginalPeer() async throws {
        let f = try AudioDesks()
        defer { f.close() }
        try await f.start()
        let speaker = LocalAudioDevice(uid: "mini", name: "Mac mini", kind: .builtIn, side: .output)
        f.mini.devices.append(speaker)
        for desk in [f.a, f.b] { desk.setEnabled(.output, true) }
        try await eventually { f.a.devices(.output).count == 3 && f.laptop.work.system != nil }
        let primary = try #require(f.a.devices(.output).first { $0.kind == .bluetooth })
        let backup = try #require(f.a.devices(.output).first { $0.name == "Mac mini" })
        f.a.select(.output, primary: primary, backup: backup)
        try await eventually { f.b.policy(.output).backup == backup }
        f.mini.devices = [speaker]
        try await eventually { f.a.selected(.output) == backup && f.mini.work.playback?.uid == "mini" }
        f.mini.devices = []
        try await eventually { f.laptop.work.system == nil && f.mini.work.playback == nil }
        #expect(f.a.selected(.output) == nil)
        f.mini.devices = f.pods
        try await eventually { f.a.selected(.output) == primary && f.mini.work.playback?.uid == "wireless" }
        let key = "audio.v1." + f.pair.idA.pin
        let saved = try #require(f.defaults.data(forKey: key))
        f.a.disable()
        f.defaults.set(saved, forKey: key)
        f.a.loadChoice()
        try await eventually { f.a.output.connected }
        #expect(f.a.policy(.output).primary == primary && f.a.policy(.output).backup == backup)
        f.pair.a.forget()
        f.a.loadChoice()
        #expect(!f.a.anyEnabled && f.a.policy(.output).primary == nil)
    }

    @Test func preferencesAreSharedButLocalGrantsAreNotAndLockDoesNotLoseSelections() async throws {
        let f = try AudioDesks()
        defer { f.close() }
        try await f.start()
        f.a.setEnabled(.output, true)
        f.b.setEnabled(.output, true)
        f.enableInput()
        try await eventually { f.a.devices(.output).count == 2 && f.laptop.work.system != nil }
        let laptop = try #require(f.a.devices(.output).first { $0.name == "MacBook Pro" })
        let pods = try #require(f.a.devices(.output).first { $0.name == "AirPods Pro" })
        f.b.select(.output, primary: laptop, backup: pods)
        try await eventually { f.mini.work.system != nil && f.laptop.work.playback?.uid == "internal" }
        #expect(f.a.policy(.output).primary == laptop && f.a.selected(.input)?.name == "AirPods Pro")
        f.a.allowLocalMicrophone(false)
        f.mini.devices = []
        try await eventually { f.a.selected(.input) == nil && f.b.selected(.input) == nil }
        f.pair.b.desktopAllowed = false
        try await eventually { !f.laptop.work.publishMicrophone && f.laptop.work.playback == nil && f.mini.work == .init() }
        f.pair.b.desktopAllowed = true
        try await eventually { f.mini.work.system != nil && f.laptop.work.publishMicrophone }
        #expect(!f.a.allowsLocalMicrophone && f.b.allowsLocalMicrophone)
        f.a.suspend(true)
        try await eventually { f.laptop.work == .init() && f.mini.work.system == nil }
        f.a.suspend(false)
        try await eventually { f.mini.work.system != nil }
        f.pair.a.disconnectCurrent()
        try await eventually { f.laptop.work == .init() && f.mini.work == .init() }
        try await f.pair.connect()
        try await eventually { f.mini.work.system != nil && f.laptop.work.publishMicrophone }
        f.a.disable()
        try await eventually { f.laptop.work == .init() && f.mini.work.system == nil }
        #expect(!f.a.anyEnabled && f.b.anyEnabled)
    }
}
