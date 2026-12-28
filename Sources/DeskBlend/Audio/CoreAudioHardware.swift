import AudioBridge
import AVFoundation
import CoreAudio
import Foundation

@MainActor final class CoreAudioHardware: AudioHardware {
    var report: (@MainActor @Sendable (AudioReport) -> Void)?
    private let engine = AudioEngine()
    private var generation = UUID()

    func recover() { engine.recover() }

    func configure(_ work: AudioWork) {
        generation = UUID()
        engine.apply(work) { [weak self, generation] value in
            guard let self, self.generation == generation else { return }
            self.report?(value)
        }
    }

    func retry() { engine.retry() }
    func terminate() { engine.terminate() }
}

/// Core Audio start/stop, device inspection and child IPC are serialized
/// off the UI and network queues. RT callbacks only touch native buffers.
private final class AudioEngine: @unchecked Sendable {
    private let queue = DispatchQueue(label: "local.deskblend.audio.hardware", qos: .userInitiated,
                                      autoreleaseFrequency: .workItem)
    private var timer: DispatchSourceTimer?
    private var report: (@MainActor @Sendable (AudioReport) -> Void)?
    private var previous: AudioReport?
    private var work = AudioWork()
    private var checkAfter: TimeInterval = 0
    private var retryAfter: TimeInterval = 0
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
    private var deviceListener: AudioObjectPropertyListenerBlock?
    private var registeredDeviceAddresses: [AudioObjectPropertyAddress] = []
    private var deviceListenerInstalled = false
    private var deviceRefreshNeeded = true
    private var deviceRefreshAfter: TimeInterval = 0
    private var devices: [LocalAudioDevice] = []
    private var defaultOutput: String?

    private let relay = VoiceRelay()
    private var authorizationCheck: TimeInterval = 0
    private var authorized = false
    private var publisher: DBPublisherRef?
    private var publisherState: Int32 = 0
    private var publisherProblem: String?
    private var speaker: (unit: DBAudioStreamRef, uid: String, remote: AudioBuffer, local: AudioBuffer)?
    private var microphone: (unit: DBAudioStreamRef, uid: String, samples: AudioBuffer)?
    private var system: (unit: DBAudioStreamRef, target: AudioBuffer, excluded: Int32)?
    private var outputProblem: String?
    private var inputProblem: String?

    func recover() { queue.async { DBAudioRemoveOrphans() } }

    func apply(_ desired: AudioWork, report: @escaping @MainActor @Sendable (AudioReport) -> Void) {
        queue.async { [self] in
            self.report = report
            previous = nil
            if work.checkMicrophone != desired.checkMicrophone { authorizationCheck = 0 }
            if work.virtualInput != desired.virtualInput || work.microphone != desired.microphone { relay.stop() }
            if let publisher, work.virtualInput != nil, work.virtualInput != desired.virtualInput {
                _ = DBAudioPublisherFeed(publisher, nil)
            }
            if work.microphone != desired.microphone, let microphone {
                DBAudioFIFOTrim(microphone.samples.fifo, 0, 0)
            }
            let needsTimer = timer == nil || work.publishMicrophone != desired.publishMicrophone
            work = desired
            guard work.scan else { stop(); return }
            installDeviceListener()
            if needsTimer { scheduleChecks() }
            tick(force: true)
        }
    }

    private func scheduleChecks() {
        timer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        let ms = work.publishMicrophone ? 75 : 400
        timer.schedule(deadline: .now() + .milliseconds(ms), repeating: .milliseconds(ms),
                       leeway: .milliseconds(10))
        timer.setEventHandler { [weak self] in self?.tick() }
        self.timer = timer
        timer.resume()
    }

    func retry() {
        queue.async { [self] in
            guard work.scan else { return }
            publisherProblem = nil
            authorizationCheck = 0
            retryAfter = 0
            tick(force: true)
        }
    }

    func terminate() {
        let done = DispatchSemaphore(value: 0)
        queue.async { [self] in stop(); done.signal() }
        _ = done.wait(timeout: .now() + 2)
    }

    private func stopSystem() {
        if let system { DBAudioStreamClose(system.unit) }
        system = nil
    }
    private func stopSpeaker() {
        if let speaker { DBAudioStreamClose(speaker.unit) }
        speaker = nil
    }
    private func stopMicrophone() {
        if let microphone { relay.stop(); DBAudioStreamClose(microphone.unit) }
        microphone = nil
    }
    private func stopPublisher() {
        if let publisher { relay.stop(); DBAudioPublisherClose(publisher) }
        publisher = nil
        publisherState = 0
    }
    private func stop() {
        timer?.cancel()
        timer = nil
        removeDeviceListener()
        relay.stop()
        stopSystem()
        stopMicrophone()
        stopSpeaker()
        stopPublisher()
        work = AudioWork()
        publisherProblem = nil
        inputProblem = nil
        outputProblem = nil
        retryAfter = 0
        devices = []
        defaultOutput = nil
        deviceRefreshNeeded = true
        deviceRefreshAfter = 0
    }

    private func tick(force: Bool = false) {
        guard work.scan else { return }
        let time = now
        let previousState = publisherState
        if let publisher {
            publisherState = DBAudioPublisherStatus(publisher)
            if publisherState < 0 {
                stopPublisher()
                publisherProblem = "无法发布 DeskBlend 麦克风，请检查系统音频录制权限后重试。"
                DBAudioRemoveOrphans()
            }
        }
        if force || time >= checkAfter || publisherState != previousState {
            checkAfter = time + 0.4
            refresh()
        }
    }

    private func installDeviceListener() {
        guard deviceListener == nil else { return }
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self else { return }
            self.deviceRefreshNeeded = true
            self.deviceRefreshAfter = 0
            self.checkAfter = 0
            self.tick()
        }
        deviceListener = listener
        let addresses = [
            AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                       mScope: kAudioObjectPropertyScopeGlobal,
                                       mElement: kAudioObjectPropertyElementMain),
            AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                       mScope: kAudioObjectPropertyScopeGlobal,
                                       mElement: kAudioObjectPropertyElementMain)
        ]
        for address in addresses {
            var address = address
            guard AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, listener) == noErr
            else { continue }
            registeredDeviceAddresses.append(address)
        }
        deviceListenerInstalled = registeredDeviceAddresses.count == addresses.count
    }

    private func removeDeviceListener() {
        guard let listener = deviceListener else { return }
        for var address in registeredDeviceAddresses {
            _ = AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, listener)
        }
        registeredDeviceAddresses.removeAll()
        deviceListener = nil
        deviceListenerInstalled = false
    }

    private func refreshDevices() {
        var result: [LocalAudioDevice] = []
        var output: String?
        DBAudioEnumerate { uid, name, builtIn, bluetooth, input, outputDevice, current in
            let uid = String(cString: uid)
            let name = String(cString: name)
            let kind: AudioDevice.Kind = builtIn ? .builtIn : (bluetooth ? .bluetooth : .other)
            if current { output = uid }
            if outputDevice { result.append(.init(uid: uid, name: name, kind: kind, side: .output)) }
            if input { result.append(.init(uid: uid, name: name, kind: kind, side: .input)) }
        }
        devices = result
        defaultOutput = output
        deviceRefreshNeeded = false
        deviceRefreshAfter = now + (deviceListenerInstalled ? 10 : 2)
    }

    private func refresh() {
        if deviceRefreshNeeded || now >= deviceRefreshAfter { refreshDevices() }
        var result = AudioReport(scanned: true, devices: devices)
        if work.checkMicrophone && now >= authorizationCheck {
            authorized = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
            authorizationCheck = now + 3
        }
        result.microphoneAuthorized = work.checkMicrophone && authorized
        if !work.publishMicrophone {
            if publisher != nil { stopPublisher() }
            publisherProblem = nil
        } else if publisher == nil && publisherProblem == nil {
            // Never let a running global tap hear a newly launched voice process.
            stopSystem()
            publisher = DBAudioPublisherStart()
            if publisher == nil { publisherProblem = "无法启动麦克风发布进程，请重试。" }
        }

        let canRetry = now >= retryAfter
        updateMicrophone(authorized: result.microphoneAuthorized, canRetry: canRetry)
        relay.update(work, capture: microphone?.samples, publisher: publisherState == 2 ? publisher : nil)
        updateOutput(defaultOutput: defaultOutput, canRetry: canRetry)
        result.playing = speaker?.remote.id
        result.capturing = system?.target.id
        result.recording = microphone != nil
        result.published = publisherState > 0
        result.reading = publisherState == 2
        result.outputProblem = outputProblem
        result.inputProblem = inputProblem ?? publisherProblem
        if previous != result {
            previous = result
            if let report { DispatchQueue.main.async { report(result) } }
        }
    }

    private func updateMicrophone(authorized: Bool, canRetry: Bool) {
        guard let requested = work.microphone, authorized else {
            stopMicrophone()
            inputProblem = work.microphone == nil ? nil : "请先允许 DeskBlend 使用麦克风。"
            return
        }
        if let microphone, microphone.uid != requested.uid || !DBAudioStreamHealthy(microphone.unit) {
            stopMicrophone()
        }
        guard microphone == nil, canRetry || inputProblem == nil else { return }
        let buffer = AudioBuffer(.input)
        var error: Int32 = 0
        if let unit = DBAudioOpenMicrophone(requested.uid, buffer.fifo, &error) {
            microphone = (unit, requested.uid, buffer)
            inputProblem = nil
        } else {
            inputProblem = "无法打开所选麦克风（\(error)），正在重试。"
            retryAfter = now + 2
        }
    }

    private func updateOutput(defaultOutput: String?, canRetry: Bool) {
        // Release a sender's muting tap before attempting to open the new
        // speaker. An unavailable player must never strand a muted source.
        if let system, system.target != work.system && system.target != speaker?.local { stopSystem() }
        if let speaker, speaker.remote != work.playback?.stream || speaker.uid != work.playback?.uid ||
            !DBAudioStreamHealthy(speaker.unit) {
            stopSystem()
            stopSpeaker()
        }
        if work.playback == nil && work.system == nil {
            stopSystem()
            outputProblem = nil
            return
        }
        var error: Int32 = 0
        if let request = work.playback {
            if let speaker {
                DBAudioStreamVolume(speaker.unit, request.volume)
            } else if canRetry || outputProblem == nil {
                let local = AudioBuffer(.output)
                if let unit = DBAudioOpenPlayer(request.uid, request.stream.fifo, local.fifo, request.volume, &error) {
                    speaker = (unit, request.uid, request.stream, local)
                    outputProblem = nil
                } else {
                    outputProblem = "无法打开所选输出（\(error)），正在重试。"
                    retryAfter = now + 2
                    return
                }
            } else { return }
        }
        // Leave system defaults untouched. If the receiving Mac already uses
        // this device, Core Audio mixes its apps with our player directly.
        let redirect = work.playback?.redirectLocal == true && speaker?.uid != defaultOutput
        let target = work.system ?? (redirect ? speaker?.local : nil)
        let excluded = publisher.map(DBAudioPublisherPID) ?? 0
        if let system, system.target != target || system.excluded != excluded || !DBAudioStreamHealthy(system.unit) {
            stopSystem()
        }
        guard let target else { outputProblem = nil; return }
        guard system == nil, publisher == nil || publisherState > 0, canRetry || outputProblem == nil else { return }
        if let unit = DBAudioOpenSystem(excluded, target.fifo, &error) {
            system = (unit, target, excluded)
            outputProblem = nil
        } else {
            outputProblem = "无法采集应用声音（\(error)），请检查系统音频录制权限。"
            retryAfter = now + 3
        }
    }
}
