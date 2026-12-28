import AudioBridge
import Foundation

/// Only the hardware queue changes the relay. The timer receives an immutable
/// snapshot. Draining it before a route change protects the lifetime of the
/// inherited socket and keeps device and permission checks off the PCM path.
final class VoiceRelay {
    struct Job: @unchecked Sendable, Equatable {
        let capture: AudioBuffer?
        let remote: AudioBuffer?
        let local: AudioBuffer?
        let input: AudioBuffer?
        let publisher: DBPublisherRef?

        func pump() {
            pump { frame in
                guard let publisher else { return }
                _ = frame.withUnsafeBytes {
                    DBAudioPublisherFeed(publisher, $0.bindMemory(to: Int16.self).baseAddress!)
                }
            }
        }

        func pump(publish: (Data) -> Void) {
            if let capture {
                // With a local reader this job owns both ends of the monitor.
                // Preserve the queued path until every earlier frame has drained.
                let direct = local.map { $0 === input && DBAudioFIFOAvailable($0.fifo) == 0 } ?? false
                for _ in 0..<3 {
                    guard let frame = capture.pop() else { break }
                    remote?.push(frame)
                    if direct { publish(frame) }
                    else { local?.push(frame) }
                }
                if direct { return }
            }
            if let input {
                for _ in 0..<3 {
                    guard let frame = input.pop() else { break }
                    publish(frame)
                }
            }
        }
    }

    private let queue = DispatchQueue(label: "local.deskblend.audio.voice", qos: .userInitiated)
    private var timer: DispatchSourceTimer?
    private var current: Job?

    func update(_ work: AudioWork, capture: AudioBuffer?, publisher: DBPublisherRef?) {
        let job = Job(capture: capture, remote: work.microphone?.remote,
                      local: publisher == nil ? nil : work.microphone?.local,
                      input: publisher == nil ? nil : work.virtualInput, publisher: publisher)
        guard job != current else { return }
        stop()
        guard capture != nil || job.input != nil else { return }
        current = job
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(10), leeway: .milliseconds(2))
        timer.setEventHandler { job.pump() }
        self.timer = timer
        timer.resume()
    }

    func stop() {
        guard let timer else { return }
        timer.cancel()
        queue.sync {}
        self.timer = nil
        current = nil
    }
}
