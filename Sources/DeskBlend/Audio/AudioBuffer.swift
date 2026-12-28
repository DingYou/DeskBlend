import AudioBridge
import Foundation

struct AudioPacket: Sendable {
    let data: Data
    let silent: Bool
}

/// Lifetime is shared by the I/O unit and one network or publisher queue.
/// They exclusively own opposite ends of the native SPSC buffer.
final class AudioBuffer: @unchecked Sendable, Equatable {
    static func == (lhs: AudioBuffer, rhs: AudioBuffer) -> Bool { lhs === rhs }

    let id = UUID()
    let side: AudioSide
    let fifo: DBAudioFIFORef

    init(_ side: AudioSide) {
        self.side = side
        fifo = DBAudioFIFOCreate(UInt32(side.channels))!
    }
    deinit { DBAudioFIFOFree(fifo) }

    var dropped: UInt64 { DBAudioFIFODropped(fifo) }

    func trackSilence() {
        DBAudioFIFOTrackSilence(fifo, true)
    }

    @discardableResult func push(_ data: Data) -> Bool {
        guard data.count == side.bytesPerPacket else { return false }
        return data.withUnsafeBytes {
            DBAudioFIFOWrite(fifo, $0.bindMemory(to: Int16.self).baseAddress!, 480)
        }
    }

    func pop() -> Data? {
        readPacket(compactSilence: false)?.data
    }

    func popPacket() -> AudioPacket? {
        readPacket(compactSilence: true)
    }

    private func readPacket(compactSilence: Bool) -> AudioPacket? {
        guard DBAudioFIFOAvailable(fifo) >= 480 else { return nil }
        DBAudioFIFOTrim(fifo, 8 * 480, 4 * 480)
        if compactSilence && DBAudioFIFOConsumeSilentPacket(fifo) {
            return AudioPacket(data: Data(), silent: true)
        }
        var packet = Data(count: side.bytesPerPacket)
        let read = packet.withUnsafeMutableBytes {
            DBAudioFIFORead(fifo, $0.bindMemory(to: Int16.self).baseAddress!, 480)
        }
        return read ? AudioPacket(data: packet, silent: false) : nil
    }
}
