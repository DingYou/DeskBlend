import AudioBridge
import Foundation
import Testing
@testable import DeskBlend

struct AudioConversionTests {
    @Test(arguments: [8000, 16000, 24000, 44100, 48000, 96000])
    func conversionAcrossUnevenHardwareCallbacks(_ rate: Int) throws {
        let stream = AudioBuffer(.output)
        let encoder = try #require(DBAudioConverterCreate(stream.fifo, Double(rate)))
        let decoder = try #require(DBAudioConverterCreate(stream.fifo, Double(rate)))
        defer { DBAudioConverterFree(encoder); DBAudioConverterFree(decoder) }
        let count = rate / 20
        let left = [Float](repeating: 0.75, count: count)
        let right = [Float](repeating: -0.5, count: count)
        var remaining = count
        while remaining > 0 {
            let n = min(remaining, 127)
            DBAudioEncode(encoder, left, right, 1, UInt32(n))
            remaining -= n
        }
        #expect(abs(Int(DBAudioFIFOAvailable(stream.fifo)) - 2400) <= 1)
        var samples = [Float](repeating: .nan, count: (count / 2) * 2)
        DBAudioRender(decoder, &samples, 2, UInt32(count / 2), 0.5, false)
        #expect(samples.enumerated().allSatisfy { abs($1 - ($0 % 2 == 0 ? 0.375 : -0.25)) < 0.001 })
    }

    @Test(arguments: [-250, 250])
    func compensatesForIndependentClocksDuringLongSessions(_ ppm: Int) throws {
        let stream = AudioBuffer(.input)
        let output = try #require(DBAudioConverterCreate(stream.fifo, 48000))
        defer { DBAudioConverterFree(output) }
        var pcm = [Float](repeating: 0, count: 480)
        let packet = Data(repeating: 32, count: AudioSide.input.bytesPerPacket)
        for _ in 0..<4 { _ = stream.push(packet) }
        var remainder = 0
        var shortReads = 0
        // Ten minutes of two independent device clocks without waiting in real time.
        for _ in 0..<60_000 {
            DBAudioRender(output, &pcm, 1, 480, 1, false)
            if pcm.first! < 0.2 || pcm.last! < 0.2 { shortReads += 1 }
            remainder += 1_000_000 + ppm
            while remainder >= 1_000_000 {
                _ = stream.push(packet)
                remainder -= 1_000_000
            }
        }
        #expect(shortReads == 0)
        #expect(stream.dropped == 0)
        #expect(DBAudioFIFOAvailable(stream.fifo) <= 7 * 480)
    }

    @Test func waitsForEnoughHeadroomForAJitterySender() throws {
        let buffer = AudioBuffer(.input)
        let render = try #require(DBAudioConverterCreate(buffer.fifo, 48000))
        defer { DBAudioConverterFree(render) }
        let packet = Data(repeating: 32, count: AudioSide.input.bytesPerPacket)
        var samples = [Float](repeating: -1, count: 512)
        for _ in 0..<3 { #expect(buffer.push(packet)) }
        DBAudioRender(render, &samples, 1, 512, 1, false)
        #expect(samples.allSatisfy { $0 == 0 })
        #expect(buffer.push(packet))
        for _ in 0..<3 {
            DBAudioRender(render, &samples, 1, 512, 1, false)
            #expect(samples.allSatisfy { $0 > 0.2 })
        }
    }

    @Test func noReplayAfterUnderrunAndNoNaNOrWraparound() throws {
        let buffer = AudioBuffer(.input)
        #expect(DBAudioConverterCreate(buffer.fifo, .nan) == nil)
        #expect(DBAudioConverterCreate(buffer.fifo, 0) == nil)
        let writer = try #require(DBAudioConverterCreate(buffer.fifo, 48000))
        let reader = try #require(DBAudioConverterCreate(buffer.fifo, 48000))
        defer { DBAudioConverterFree(writer); DBAudioConverterFree(reader) }
        let bad = [Float](repeating: .infinity, count: 480)
        let loud = [Float](repeating: 3, count: 1440)
        var result = [Float](repeating: 1, count: 480)
        DBAudioEncode(writer, bad, bad, 1, 480)
        DBAudioRender(reader, &result, 1, 480, 1, false)
        #expect(result.allSatisfy { $0 == 0 })
        DBAudioEncode(writer, loud, loud, 1, 1440)
        DBAudioRender(reader, &result, 1, 480, 1, false)
        #expect(result.allSatisfy { $0 == 0 })
        DBAudioRender(reader, &result, 1, 480, 1, false)
        #expect(result.last! > 0.99)
        DBAudioRender(reader, &result, 1, 480, 1, true)
        #expect(result.allSatisfy { $0 <= 1 && $0 > 0.99 })
        DBAudioRender(reader, &result, 1, 480, 1, false)
        DBAudioRender(reader, &result, 1, 480, 1, false)
        #expect(result.allSatisfy { $0 == 0 })
    }
}
