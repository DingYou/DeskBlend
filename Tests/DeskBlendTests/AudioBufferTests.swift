import AudioBridge
import Foundation
import Testing
@testable import DeskBlend

struct AudioBufferTests {
    @Test func localRelayKeepsTheEmptyMonitorEmptyAndFeedsBothDestinations() {
        let capture = AudioBuffer(.input), remote = AudioBuffer(.input), local = AudioBuffer(.input)
        let job = VoiceRelay.Job(capture: capture, remote: remote, local: local, input: local, publisher: nil)
        let packets = (1...4).map { Data(repeating: UInt8($0), count: AudioSide.input.bytesPerPacket) }
        for packet in packets { #expect(capture.push(packet)) }
        var received = [Data]()
        job.pump { frame in
            #expect(DBAudioFIFOAvailable(local.fifo) == 0)
            received.append(frame)
        }
        #expect(received == Array(packets.prefix(3)))
        job.pump { received.append($0) }
        #expect(received == packets)
        for packet in packets { #expect(remote.pop() == packet) }
        #expect(local.pop() == nil && capture.pop() == nil && remote.pop() == nil)
    }

    @Test func relayPreservesQueuedFramesAndNeverSubstitutesAnotherSource() {
        let capture = AudioBuffer(.input), local = AudioBuffer(.input), separate = AudioBuffer(.input)
        let packets = (1...5).map { Data(repeating: UInt8($0), count: AudioSide.input.bytesPerPacket) }
        #expect(local.push(packets[0]))
        for packet in packets[1...3] { #expect(capture.push(packet)) }
        let job = VoiceRelay.Job(capture: capture, remote: nil, local: local, input: local, publisher: nil)
        var received = [Data]()
        job.pump { received.append($0) }
        #expect(received == Array(packets.prefix(3)))
        job.pump { received.append($0) }
        #expect(received == Array(packets.prefix(4)))
        #expect(capture.push(packets[0]))
        #expect(separate.push(packets[4]))
        let other = VoiceRelay.Job(capture: capture, remote: nil, local: local, input: separate, publisher: nil)
        other.pump { received.append($0) }
        #expect(received == packets)
        #expect(local.pop() == packets[0])
    }

    @Test func dataIsFramedAndKeepsTheLatestAudioAfterAStall() throws {
        for side in AudioSide.allCases {
            let buffer = AudioBuffer(side)
            #expect(buffer.pop() == nil)
            #expect(!buffer.push(Data(repeating: 1, count: side.bytesPerPacket - 1)))
            for i in 0..<12 {
                #expect(buffer.push(Data(repeating: UInt8(i), count: side.bytesPerPacket)))
            }
            let frame = try #require(buffer.pop())
            #expect(frame == Data(repeating: 8, count: side.bytesPerPacket))
            #expect(buffer.dropped == 8 * 480)
            for i in 9..<12 {
                #expect(buffer.pop() == Data(repeating: UInt8(i), count: side.bytesPerPacket))
            }
            #expect(buffer.pop() == nil)
        }
    }

    @Test func boundedWrappingStorageNeverReplaysPreviousSamples() throws {
        #expect(DBAudioFIFOCreate(0) == nil)
        #expect(DBAudioFIFOCreate(3) == nil)
        let buffer = AudioBuffer(.output)
        for i in 0..<1000 {
            let bytes = Data(repeating: UInt8(truncatingIfNeeded: i), count: AudioSide.output.bytesPerPacket)
            #expect(buffer.push(bytes))
            #expect(buffer.pop() == bytes)
        }
        let full = Data(repeating: 101, count: AudioSide.output.bytesPerPacket)
        var accepted = 0
        for _ in 0..<100 where buffer.push(full) { accepted += 1 }
        #expect(accepted > 0 && accepted <= 25)
        #expect(buffer.dropped == UInt64(100 - accepted) * 480)
    }

    @Test func packetSilenceIsRecordedAtTheFifoBoundary() throws {
        let buffer = AudioBuffer(.input)
        buffer.trackSilence()
        #expect(buffer.push(Data(repeating: 0, count: buffer.side.bytesPerPacket)))
        #expect(buffer.popPacket()?.silent == true)
        var loud = Data(repeating: 0, count: buffer.side.bytesPerPacket)
        loud[0] = 1
        #expect(buffer.push(loud))
        #expect(buffer.popPacket()?.silent == false)
    }

    @Test(arguments: AudioSide.allCases)
    func wireSilenceConsumesOnePacketWithoutMakingPCM(_ side: AudioSide) throws {
        let buffer = AudioBuffer(side)
        buffer.trackSilence()
        let silent = Data(count: side.bytesPerPacket)
        var signal = silent
        signal[signal.count - 1] = 1
        for _ in 0..<24 {
            #expect(buffer.push(silent))
            #expect(buffer.push(signal))
            #expect(buffer.push(silent))
            let marker = try #require(buffer.popPacket())
            #expect(marker.silent)
            #expect(marker.data.isEmpty)
            let next = try #require(buffer.popPacket())
            #expect(!next.silent && next.data == signal)
            #expect(buffer.pop() == silent)
            #expect(buffer.popPacket() == nil)
        }
        #expect(buffer.dropped == 0)
    }

    @Test func silenceAcrossRingBoundaryPreservesTheNextSample() throws {
        let buffer = AudioBuffer(.input)
        buffer.trackSilence()
        var part = [Int16](repeating: 0, count: 137)
        #expect(part.withUnsafeMutableBufferPointer { samples in
            DBAudioFIFOWrite(buffer.fifo, samples.baseAddress!, 137) &&
                DBAudioFIFORead(buffer.fifo, samples.baseAddress!, 137)
        })
        let silent = Data(count: buffer.side.bytesPerPacket)
        for _ in 0..<19 {
            #expect(buffer.push(silent))
            #expect(buffer.pop() == silent)
        }
        var signal = silent
        signal[0] = 1
        #expect(buffer.push(silent))
        #expect(buffer.push(signal))
        let packet = try #require(buffer.popPacket())
        #expect(packet.silent && packet.data.isEmpty)
        #expect(buffer.pop() == signal)
        #expect(buffer.dropped == 0)
    }

    @Test func packetSilenceSurvivesUnevenNativeWrites() throws {
        let fifo = try #require(DBAudioFIFOCreate(1))
        defer { DBAudioFIFOFree(fifo) }
        DBAudioFIFOTrackSilence(fifo, true)
        var samples = [Int16](repeating: 0, count: 480)
        #expect(samples.withUnsafeBufferPointer { DBAudioFIFOWrite(fifo, $0.baseAddress!, 1) })
        #expect(samples.withUnsafeBufferPointer { DBAudioFIFOWrite(fifo, $0.baseAddress! + 1, 479) })
        #expect(DBAudioFIFOPacketSilent(fifo))
        samples[1] = 1
        #expect(samples.withUnsafeBufferPointer { DBAudioFIFOWrite(fifo, $0.baseAddress!, 480) })
        #expect(DBAudioFIFOPacketSilent(fifo))
        var output = [Int16](repeating: 0, count: 480)
        #expect(output.withUnsafeMutableBufferPointer { DBAudioFIFORead(fifo, $0.baseAddress!, 480) })
        #expect(!DBAudioFIFOPacketSilent(fifo))
    }
}
