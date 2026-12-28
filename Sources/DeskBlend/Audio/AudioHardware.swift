import Foundation

/// The HAL UID never leaves the Mac. The controller maps it to an advertised
/// reference only after the owner has enabled that direction.
struct LocalAudioDevice: Equatable, Sendable {
    let uid: String
    let name: String
    let kind: AudioDevice.Kind
    let side: AudioSide

    func reference(owner: String) -> AudioDevice {
        AudioDevice(uid: uid, name: name, kind: kind, owner: owner, side: side)
    }
}

struct AudioWork: Equatable, Sendable {
    struct Playback: Equatable, Sendable {
        let uid: String
        let stream: AudioBuffer
        let volume: Float
        let redirectLocal: Bool
    }
    struct Recording: Equatable, Sendable {
        let uid: String
        let remote: AudioBuffer?
        let local: AudioBuffer?
    }
    var scan = false
    var checkMicrophone = false
    var publishMicrophone = false
    var virtualInput: AudioBuffer?
    var microphone: Recording?
    var playback: Playback?
    var system: AudioBuffer?
}

struct AudioReport: Equatable, Sendable {
    var scanned = false
    var devices: [LocalAudioDevice] = []
    var playing: UUID?
    var capturing: UUID?
    var recording = false
    var microphoneAuthorized = true
    var published = false
    var reading = false
    var outputProblem: String?
    var inputProblem: String?
}

@MainActor protocol AudioHardware: AnyObject {
    var report: (@MainActor @Sendable (AudioReport) -> Void)? { get set }
    func configure(_ work: AudioWork)
    func retry()
    func terminate()
}
