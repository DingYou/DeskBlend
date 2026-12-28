import Foundation
import Observation

@MainActor @Observable final class AudioSharing {
    private struct Settings: Codable, Equatable {
        var enabled = false
        var policy = AudioPolicy()
    }

    private struct Options: Codable, Equatable {
        var output = Settings()
        var input = Settings()
        var localMicrophone = false
        var muted = false
        var volume: Float = 1

        subscript(side: AudioSide) -> Settings {
            get { side == .output ? output : input }
            set { if side == .output { output = newValue } else { input = newValue } }
        }
    }

    private struct Saved: Codable {
        let peer: String
        let options: Options
    }

    let links: Connections
    let output: AudioLane
    let input: AudioLane
    private let hardware: any AudioHardware
    private let defaults: UserDefaults
    private var key: String? { links.localPin.map { "audio.v1." + $0 } }
    private var options = Options()
    private var remote: [AudioSide: AudioOffer] = [:]
    private var local: [AudioSide: AudioOffer] = [:]
    private(set) var report = AudioReport()
    private(set) var suspended = false
    private(set) var permissionPending = false
    private(set) var permissionDenied = false
    @ObservationIgnored private var permissionRequest = UUID()
    private var online = false
    @ObservationIgnored private var terminated = false
    @ObservationIgnored private var previous = AudioWork()
    @ObservationIgnored private var monitor: (id: String, buffer: AudioBuffer)?

    init(links: Connections, defaults: UserDefaults, hardware: any AudioHardware) {
        self.links = links
        self.defaults = defaults
        self.hardware = hardware
        input = AudioLane(links: links)
        output = AudioLane(links: links)
        input.changed = { [weak self] in self?.reconcile() }
        output.changed = { [weak self] in self?.reconcile() }
        links.onAudioRoute = { [weak self] in self?.updateRoute($0) }
        links.onAudioSignal = { [weak self] in self?.receive($0) }
        hardware.report = { [weak self] report in
            guard let self, !self.terminated, self.previous.scan, self.report != report else { return }
            self.report = report
            self.advertise()
            self.reconcile()
        }
        loadChoice()
        updateRoute(links.supportsAudio)
    }

    var anyEnabled: Bool { options.output.enabled || options.input.enabled }
    var allowsLocalMicrophone: Bool { options.localMicrophone }
    var muted: Bool { options.muted }
    var peerMuted: Bool { remote[.input]?.muted == true }
    var volume: Float { options.volume }

    func enabled(_ side: AudioSide) -> Bool { options[side].enabled }
    func peerEnabled(_ side: AudioSide) -> Bool { remote[side] != nil }
    func peerState(_ side: AudioSide) -> AudioOffer.State { remote[side]?.state ?? .idle }
    func policy(_ side: AudioSide) -> AudioPolicy { options[side].policy }

    func devices(_ side: AudioSide) -> [AudioDevice] {
        (local[side]?.devices ?? []) + (remote[side]?.devices ?? [])
    }

    func selected(_ side: AudioSide) -> AudioDevice? {
        guard local[side] != nil, remote[side] != nil else { return nil }
        return policy(side).choose(devices(side))
    }

    func setEnabled(_ side: AudioSide, _ value: Bool) {
        guard value != enabled(side), !value || editable else { return }
        options[side].enabled = value
        if side == .input && !value { options.localMicrophone = false; cancelPermission() }
        changed()
    }

    func requestMicrophone(using request: @escaping @MainActor () async -> Bool) {
        guard !permissionPending, editable, enabled(.input) else { return }
        permissionRequest = UUID()
        permissionPending = true
        Task { [weak self, permissionRequest] in
            let allowed = await request()
            guard let self, self.permissionRequest == permissionRequest else { return }
            self.permissionPending = false
            self.permissionDenied = !allowed
            if allowed { self.allowLocalMicrophone(true) }
        }
    }

    private func cancelPermission() {
        permissionRequest = UUID()
        permissionPending = false
        permissionDenied = false
    }

    func allowLocalMicrophone(_ allow: Bool) {
        guard !allow || editable && enabled(.input), options.localMicrophone != allow else { return }
        options.localMicrophone = allow
        changed()
    }

    func setMuted(_ value: Bool) {
        guard enabled(.input), value != muted else { return }
        options.muted = value
        changed()
    }

    func setVolume(_ value: Float) {
        guard value.isFinite else { return }
        options.volume = max(0, min(1, value))
        save()
        reconcile()
    }

    func select(_ side: AudioSide, primary: AudioDevice?, backup: AudioDevice?) {
        guard editable, enabled(side), let owner = links.localPin else { return }
        let previous = policy(side)
        let choices = devices(side) + [previous.primary, previous.backup].compactMap { $0 }
        guard [primary, backup].compactMap({ $0 }).allSatisfy({ choices.contains($0) }) else { return }
        options[side].policy.edit(primary: primary, backup: backup, editor: owner)
        changed()
    }

    func recover() { (hardware as? CoreAudioHardware)?.recover() }
    func retry() { hardware.retry() }

    private var editable: Bool { !terminated && !suspended && links.trusted != nil && links.localPin != nil }

    func loadChoice() {
        if let key, let owner = links.localPin, let data = defaults.data(forKey: key),
           let saved = try? JSONDecoder().decode(Saved.self, from: data),
           saved.peer == links.trusted?.pin, (0...1).contains(saved.options.volume),
           AudioSide.allCases.allSatisfy({ saved.options[$0].policy.valid(from: owner, peer: saved.peer, side: $0) }) {
            options = saved.options
        } else { options = Options() }
        advertise()
        reconcile()
    }

    private func save() {
        guard let key, let peer = links.trusted?.pin,
              let data = try? JSONEncoder().encode(Saved(peer: peer, options: options)) else { return }
        defaults.set(data, forKey: key)
    }

    private func changed() {
        save()
        advertise()
        reconcile()
    }

    func disable() {
        cancelPermission()
        guard anyEnabled else { return }
        options.output.enabled = false
        options.input.enabled = false
        options.localMicrophone = false
        changed()
    }

    func forgetChoice() {
        cancelPermission()
        options = Options()
        if let key { defaults.removeObject(forKey: key) }
        remote = [:]
        advertise()
        reconcile()
    }

    func suspend(_ value: Bool) {
        guard value != suspended else { return }
        suspended = value
        updateRoute(!value && links.supportsAudio)
    }

    func terminate() {
        terminated = true
        updateRoute(false)
        hardware.report = nil
        hardware.terminate()
    }

    private func updateRoute(_ supported: Bool) {
        cancelPermission()
        if online { links.publish(.audio(.stop)) }
        online = supported && !suspended && !terminated
        remote = [:]
        local = [:]
        report = AudioReport()
        advertise()
        reconcile()
    }

    private func advertise(answer: AudioSide? = nil) {
        guard online, let pin = links.localPin else { return }
        for side in AudioSide.allCases {
            let current = local[side]
            if enabled(side), report.scanned {
                if let other = remote[side] {
                    let merged = policy(side).newest(other.policy)
                    if merged != policy(side) { options[side].policy = merged; save() }
                }
                let allowed = side == .output || allowsLocalMicrophone && report.microphoneAuthorized
                let inventory = allowed ? report.devices.filter { $0.side == side }.prefix(24).map {
                    $0.reference(owner: pin)
                } : []
                let muted = side == .input && self.muted
                let id = current?.muted == muted ? current?.id : nil
                let problem = side == .output ? report.outputProblem : report.inputProblem
                let active = side == .output ? report.capturing != nil : report.recording
                let state: AudioOffer.State = problem != nil ? .failed : (active ? .active : .idle)
                local[side] = AudioOffer(id: id ?? UUID(), policy: policy(side), devices: inventory,
                                         muted: muted, state: state)
            } else { local[side] = nil }
            if local[side] != current || answer == side { links.publish(.audio(.options(side, local[side]))) }
        }
    }

    private func receive(_ signal: AudioSignal) {
        guard online, let peer = links.online?.pin, let pin = links.localPin else { return }
        switch signal {
        case .stop:
            remote = [:]
        case .options(let side, let incoming):
            guard incoming?.valid(from: peer, peer: pin, side: side) != false else { return }
            let first = remote[side] == nil && incoming != nil
            remote[side] = incoming
            advertise(answer: first ? side : nil)
        case .listen(let side, let sender, let receiver, let device, let port, let ticket):
            let lane = side == .input ? input : output
            lane.dial(sender: sender, receiver: receiver, device: device, port: port, ticket: ticket)
            return
        }
        reconcile()
    }

    private func route(_ side: AudioSide) -> AudioLane.Route? {
        guard let local = local[side], let remote = remote[side],
              let device = selected(side) else { return nil }
        let owned = device.owner == links.localPin
        return .init(local: local.id, peer: remote.id, device: device, sending: side == .input ? owned : !owned)
    }

    private func uid(_ device: AudioDevice) -> String? {
        guard device.owner == links.localPin else { return nil }
        return report.devices.first { $0.reference(owner: device.owner).id == device.id }?.uid
    }

    private func reconcile() {
        var work = AudioWork()
        work.scan = online && anyEnabled
        work.checkMicrophone = work.scan && enabled(.input) && allowsLocalMicrophone
        if !work.scan { report = AudioReport() }
        let speaker = route(.output)
        output.prepare(speaker)
        if let speaker, speaker.sending {
            if output.connected { work.system = output.buffer }
        } else if let speaker, let uid = uid(speaker.device) {
            output.listen(ready: report.playing != nil && report.playing == output.buffer?.id)
            if let buffer = output.buffer {
                work.playback = .init(uid: uid, stream: buffer, volume: volume,
                                      redirectLocal: output.connected && peerState(.output) == .active)
            }
        }

        work.publishMicrophone = local[.input] != nil && remote[.input] != nil
        let mic = muted || peerMuted ? nil : route(.input)
        let reader = report.published && report.reading
        input.prepare(mic?.sending == true || reader ? mic : nil)
        if let mic, mic.sending, let uid = uid(mic.device), allowsLocalMicrophone {
            if reader && monitor?.id != mic.device.id { monitor = (mic.device.id, AudioBuffer(.input)) }
            if reader || input.connected {
                work.microphone = .init(uid: uid, remote: input.connected ? input.buffer : nil,
                                        local: reader ? monitor?.buffer : nil)
                work.virtualInput = work.microphone?.local
            }
        } else if reader {
            input.listen(ready: true)
            if input.connected { work.virtualInput = input.buffer }
        }
        if work.microphone?.local == nil { monitor = nil }
        guard previous != work else { return }
        previous = work
        hardware.configure(work)
    }
}
