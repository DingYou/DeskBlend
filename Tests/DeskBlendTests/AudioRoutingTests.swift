import Foundation
import Testing
@testable import DeskBlend

struct AudioRoutingTests {
    private let mini = String(repeating: "a", count: 64)
    private let laptop = String(repeating: "b", count: 64)

    private func device(_ name: String, _ kind: AudioDevice.Kind, _ owner: String,
                        _ side: AudioSide = .output) -> AudioDevice {
        AudioDevice(uid: name, name: name, kind: kind, owner: owner, side: side)
    }

    @Test func autoSelectsAirPodsOnEitherMacThenTheLaptopEvenWhenEnumeratedInReverse() {
        for side in AudioSide.allCases {
            let pods = device("AirPods Pro", .bluetooth, mini, side)
            let laptopDevice = device("MacBook Pro", .builtIn, laptop, side)
            let builtIn = device("Mac mini", .builtIn, mini, side)
            let policy = AudioPolicy()
            #expect(policy.choose([builtIn, laptopDevice, pods]) == pods)
            #expect(policy.choose([laptopDevice, builtIn]) == laptopDevice)
            #expect(policy.choose([builtIn, laptopDevice]) == laptopDevice)
            #expect(policy.choose([pods, laptopDevice, builtIn]) == pods)
            #expect(policy.choose([device("Other", .bluetooth, mini, side)]) == nil)
        }
    }

    @Test func offlineSelectionsAreRememberedAndNeverPickAnUnrelatedMicrophone() {
        let pods = device("Personal", .bluetooth, mini, .input)
        let backup = device("MacBook Pro", .builtIn, laptop, .input)
        let other = device("USB", .other, laptop, .input)
        var policy = AudioPolicy()
        policy.edit(primary: pods, backup: backup, editor: mini)
        #expect(policy.choose([other]) == nil)
        #expect(policy.choose([backup, other]) == backup)
        #expect(policy.choose([backup, other, pods]) == pods)
        let renamed = AudioDevice(uid: "Personal", name: "New name", kind: .bluetooth, owner: mini, side: .input)
        #expect(policy.choose([renamed, backup]) == renamed)
    }

    @Test func concurrentEditsConvergeAndSwitchesStayLocal() throws {
        var a = AudioPolicy(), b = AudioPolicy()
        a.edit(primary: device("Mini", .builtIn, mini), backup: nil, editor: mini)
        b.edit(primary: device("MacBook", .builtIn, laptop), backup: nil, editor: laptop)
        #expect(a.newest(b) == b.newest(a))
        a = a.newest(b)
        a.edit(primary: nil, backup: nil, editor: mini)
        #expect(a.newest(b) == a)
        let valid = AudioOffer(id: UUID(), policy: a, devices: [device("Mini", .builtIn, mini)])
        #expect(valid.valid(from: mini, peer: laptop, side: .output))
        #expect(!valid.valid(from: laptop, peer: mini, side: .output))
        #expect(!valid.valid(from: mini, peer: laptop, side: .input))
        let signal = AudioSignal.options(.output, valid)
        var wire = WireCodec()
        #expect(try wire.append(WireCodec.encode(.audio(signal))) == [.audio(signal)])
        let huge = AudioOffer(id: UUID(), policy: a, devices: Array(repeating: valid.devices[0], count: 200))
        #expect(!huge.valid(from: mini, peer: laptop, side: .output))
    }

    @Test func neverTransmitsRawDeviceUIDs() throws {
        let uid = "hidden-serial-number"
        let d = AudioDevice(uid: uid, name: "Headset", kind: .bluetooth, owner: mini, side: .input)
        #expect(!String(decoding: try JSONEncoder().encode(d), as: UTF8.self).contains(uid))
        #expect(d.id != AudioDevice(uid: uid, name: "Headset", kind: .bluetooth, owner: laptop, side: .input).id)
        #expect(d.id != AudioDevice(uid: uid, name: "Headset", kind: .bluetooth, owner: mini, side: .output).id)
    }
}

@Suite @MainActor struct AudioGateTests {
    @Test func audioRequiresTrustCurrentRouteAndAnUnlockedDesktop() async throws {
        let f = try PairFixture()
        defer { f.stop() }
        var received: [AudioSignal] = []
        f.b.onAudioSignal = { received.append($0) }
        let packet = Packet.audio(.stop)
        try await f.connect()
        #expect(!f.a.supportsAudio && f.a.audioPath() == nil)
        f.a.publish(packet)
        try await f.pair()
        #expect(received.isEmpty && f.a.supportsAudio && f.b.supportsAudio)
        f.a.publish(packet)
        try await eventually { received == [.stop] }
        f.b.desktopAllowed = false
        #expect(!f.b.supportsAudio && f.b.audioPath() == nil)
        f.a.publish(packet)
        var barrier = false
        f.b.onAccessSignal = { _ in barrier = true }
        f.a.publish(.access(.query))
        try await eventually { barrier }
        #expect(received == [.stop])
        f.b.desktopAllowed = true
        f.a.forget()
        try await eventually { !f.b.supportsAudio }
    }
}
