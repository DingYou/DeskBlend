import AppKit
import CryptoKit
import Foundation
import Testing
@testable import DeskBlend

@MainActor
final class SharingPair {
    let pair: PairFixture
    let a: Sharing
    let b: Sharing
    let left = NSPasteboard.withUniqueName()
    let right = NSPasteboard.withUniqueName()
    let scratch: ScratchSpace

    init() throws {
        pair = try PairFixture()
        scratch = try ScratchSpace()
        a = Sharing(links: pair.a, board: left)
        b = Sharing(links: pair.b, board: right)
    }
    func start(clipboard: Bool = true, files: Bool = true) async throws {
        a.set(.init(clipboard: clipboard, files: files))
        b.set(.init(clipboard: clipboard, files: files))
        try await pair.connect()
        try await pair.pair()
        try await eventually { self.a.link.ready && self.b.link.ready }
    }
    func stop() {
        a.set(.off)
        b.set(.off)
        pair.stop()
        left.releaseGlobally()
        right.releaseGlobally()
        scratch.remove()
    }
}

@Suite @MainActor struct ShareFlowTests {
    @Test func fileOfferTransfersOnlyOnRequestAndCannotBeReplayed() async throws {
        let f = try SharingPair()
        defer { f.stop() }
        let url = f.scratch.url("document.txt")
        let data = Data(repeating: 97, count: 4_300_001)
        try data.write(to: url)
        let files = try #require(SelectedFiles([url]))
        #expect(f.a.files.publish(files) == nil)
        try await f.start(clipboard: false)
        let offer = try #require(f.a.files.publish(files))
        #expect(f.a.files.active.isEmpty && f.b.files.active.isEmpty)
        let result = try await f.b.files.fetch(offer, index: 0, destination: url)
        #expect(try Data(contentsOf: result) == data)
        #expect(try Data(contentsOf: url) == data)
        #expect(result.lastPathComponent == "document 2.txt")
        try await eventually { f.a.files.active.isEmpty }
        await #expect(throws: (any Error).self) {
            try await f.b.files.fetch(offer, index: 0, destination: f.scratch.url("replay"))
        }
        #expect(try f.scratch.names().count == 2)
    }

    @Test func batchCopiesFilesAndDirectoriesWithoutReplacingOriginals() async throws {
        let f = try SharingPair()
        defer { f.stop() }
        try await f.start()
        let text = f.scratch.url("Readme.txt")
        let folder = f.scratch.url("照片")
        try Data("tiny".utf8).write(to: text)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try Data([0, 127, 254]).write(to: folder.appendingPathComponent("a.bin"))
        let files = try #require(SelectedFiles([text, folder]))
        let offer = try #require(f.a.files.publish(files))
        let first = try await f.b.files.fetch(offer, index: 0, destination: text)
        let second = try await f.b.files.fetch(offer, index: 1, destination: folder)
        #expect(first.lastPathComponent == "Readme 2.txt")
        #expect(second.lastPathComponent == "照片 2")
        #expect(try Data(contentsOf: text) == Data("tiny".utf8))
        #expect(try Data(contentsOf: f.scratch.url("Readme 2.txt")) == Data("tiny".utf8))
        #expect(try Data(contentsOf: f.scratch.url("照片 2/a.bin")) == Data([0, 127, 254]))
        #expect(try Data(contentsOf: folder.appendingPathComponent("a.bin")) == Data([0, 127, 254]))
        #expect(f.left.types?.isEmpty != false && f.right.types?.isEmpty != false)
    }

    @Test func independentClipboardToggleKeepsActiveFileJob() async throws {
        let f = try SharingPair()
        defer { f.stop() }
        try await f.start()
        let source = f.scratch.url("source")
        let data = Data(repeating: 22, count: 24 * 1024 * 1024)
        try data.write(to: source)
        let files = try #require(SelectedFiles([source]))
        let offer = try #require(f.a.files.publish(files))
        let copy = Task { try await f.b.files.fetch(offer, index: 0, destination: f.scratch.url("copy")) }
        try await eventually { (f.b.files.active.first?.received ?? 0) > 0 }
        let session = f.a.link.generation
        f.a.set(.init(clipboard: false, files: true))
        try await eventually { !f.b.link.effective.clipboard }
        #expect(f.a.link.generation == session && f.b.link.effective.files)
        let result = try await copy.value
        #expect(try Data(contentsOf: result) == data)
        f.b.set(.init(clipboard: true, files: false))
        try await eventually { !f.a.link.ready }
        f.a.set(.init(clipboard: true, files: false))
        try await eventually { f.a.link.ready && f.b.link.ready }
    }

    @Test func replacedDestinationDuringFetchDoesNotInterruptControl() async throws {
        let pair = try PairFixture(), left = Desktop(), right = Desktop(), scratch = try ScratchSpace()
        defer { pair.stop(); left.cleanUp(); right.cleanUp(); scratch.remove() }
        let a = try left.app(pair.a), b = try right.app(pair.b)
        defer { a.terminate(); b.terminate() }
        try await pair.connect()
        try await pair.pair()
        for app in [a, b] {
            app.setSharing(true)
            app.setExchange(.init(clipboard: false, files: true))
        }
        try await eventually { a.desk.session.enabled && b.desk.session.enabled && a.exchange.link.ready && b.exchange.link.ready }
        let sender = a.desk.session, receiver = b.desk.session
        sender.takeOver(now: a.now)
        try await eventually { sender.role == .driving && receiver.role == .receiving }
        let session = try #require(receiver.receptionID)
        let channel = try #require(pair.a.activeMetrics)
        let generation = a.exchange.link.generation
        let source = scratch.url("source"), target = scratch.url("target"), moved = scratch.url("moved")
        let outside = scratch.url("outside")
        try Data([1, 2, 3]).write(to: source)
        for folder in [target, outside] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        }
        let files = try #require(SelectedFiles([source]))
        let offer = try #require(a.exchange.files.publish(files))
        let receive = a.exchange.link.receive
        a.exchange.link.receive = { packet in
            if case .fetch = packet {
                do {
                    try FileManager.default.moveItem(at: target, to: moved)
                    try FileManager.default.createSymbolicLink(at: target, withDestinationURL: outside)
                } catch { Issue.record(error) }
            }
            await receive(packet)
        }
        let down = InputFrame(.key(code: 16, action: .down, keyboard: 40, repeated: false))
        let up = InputFrame(.key(code: 16, action: .up, keyboard: 40, repeated: false))
        #expect(sender.local(down, at: .zero, now: a.now))
        try await eventually { right.keyboard.frames.last == down }
        await #expect(throws: TransferError.disk) {
            try await b.exchange.files.fetch(offer, index: 0, destination: target.appendingPathComponent("payload"))
        }
        try await eventually { a.exchange.files.active.isEmpty && b.exchange.files.active.isEmpty }
        for folder in [moved, outside] {
            #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
        }
        #expect(sender.local(up, at: .zero, now: a.now))
        try await eventually { right.keyboard.frames.last == up }
        #expect(Array(right.keyboard.frames.suffix(2)) == [down, up])
        #expect(receiver.receptionID == session && pair.a.activeMetrics === channel)
        #expect(a.exchange.link.ready && a.exchange.link.generation == generation)
        a.exchange.link.receive = receive
        // A cancelled selection is single-use. Copy again on the same connection.
        let again = try #require(SelectedFiles([source]))
        let retry = try #require(a.exchange.files.publish(again))
        let result = try await b.exchange.files.fetch(retry, index: 0, destination: scratch.url("retry"))
        #expect(try Data(contentsOf: result) == Data([1, 2, 3]))
    }

    @Test func inputLatencyDuringFileCopy() async throws {
        let f = try SharingPair()
        defer { f.stop() }
        let local = TestDevice(), remote = TestDevice()
        let key = "local.deskblend.copy.load.\(UUID())"
        let da = try #require(UserDefaults(suiteName: key + ".a"))
        let db = try #require(UserDefaults(suiteName: key + ".b"))
        defer { da.removePersistentDomain(forName: key + ".a"); db.removePersistentDomain(forName: key + ".b") }
        let a = DeskController(links: f.pair.a, device: local, screens: SessionFixture.desk.local, defaults: da)
        let b = DeskController(links: f.pair.b, device: remote, screens: SessionFixture.desk.remote, defaults: db)
        a.setReady(true)
        b.setReady(true)
        try await f.start()
        try await eventually { a.session.enabled && b.session.enabled }
        let clock = { ProcessInfo.processInfo.systemUptime }
        a.session.takeOver(now: clock())
        try await eventually { a.session.role == .driving && b.session.role == .receiving }
        let size = max(32, min(1024, Int(ProcessInfo.processInfo.environment["DESKBLEND_TRANSFER_MIB"] ?? "") ?? 32))
        let src = f.scratch.url("bulk.bin")
        try Data("start".utf8).write(to: src)
        let file = try FileHandle(forWritingTo: src)
        try file.seek(toOffset: UInt64(size * 1024 * 1024 - 3))
        try file.write(contentsOf: Data("end".utf8))
        try file.close()
        let selected = try #require(SelectedFiles([src]))
        let offer = try #require(f.a.files.publish(selected))
        let sentKey = InputFrame(.key(code: 16, action: .down, keyboard: 40, repeated: false))
        let released = InputFrame(.key(code: 16, action: .up, keyboard: 40, repeated: false))
        var times = [TimeInterval](), delays = [Double]()
        b.session.onDelivered = { input in
            if input == released, times.indices.contains(delays.count) {
                delays.append((clock() - times[delays.count]) * 1000)
            }
        }
        let start = clock()
        let copying = Task { try await f.b.files.fetch(offer, index: 0, destination: f.scratch.url("received.bin")) }
        var observedProgress = false
        repeat {
            let now = clock()
            a.tick(now: now)
            b.tick(now: now)
            if let job = f.b.files.active.first, job.received > 0 { observedProgress = true }
            guard a.session.role == .driving, b.session.role == .receiving, now - start < 20 else {
                copying.cancel()
                throw WireError.timeout
            }
            let dx: CGFloat = times.count.isMultiple(of: 2) ? 1 : -1
            for _ in 0..<6 {
                _ = a.session.local(.init(.move(delta: .init(x: dx, y: 0), drag: nil, pressure: 0)), at: .zero, now: now)
            }
            times.append(clock())
            _ = a.session.local(sentKey, at: .zero, now: now)
            _ = a.session.local(released, at: .zero, now: now)
            try await Task.sleep(for: .milliseconds(4))
        } while !f.b.files.active.isEmpty
        let result = try await copying.value
        let elapsed = clock() - start
        try await eventually { delays.count == times.count }
        #expect(remote.frames.filter { $0 == sentKey }.count == times.count)
        #expect(f.pair.a.latency.timeouts == 0 && f.pair.b.latency.timeouts == 0)
        #expect(observedProgress && delays.count > 1)
        let data = try FileHandle(forReadingFrom: result)
        defer { try? data.close() }
        #expect(try data.read(upToCount: 5) == Data("start".utf8))
        try data.seek(toOffset: UInt64(size * 1024 * 1024 - 3))
        #expect(try data.read(upToCount: 3) == Data("end".utf8))
        let sorted = delays.sorted()
        print("Bulk TLS \(size) MiB in \(String(format: "%.3f", elapsed))s · \(times.count) key pairs, \(times.count * 6) moves · one-way test keyup median \(Latency.format(sorted[sorted.count / 2])) ms, p95 \(Latency.format(sorted[Int(Double(sorted.count) * 0.95)])) ms")
    }

    @Test(arguments: [0, 1, 2, 3])
    func cancelAndDisconnectCleanUp(_ scenario: Int) async throws {
        let f = try SharingPair()
        defer { f.stop() }
        try await f.start()
        let file = f.scratch.url("large")
        _ = FileManager.default.createFile(atPath: file.path, contents: nil)
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: 128 * 1024 * 1024)
        try handle.close()
        let selection = try #require(SelectedFiles([file]))
        let offer = try #require(f.b.files.publish(selection))
        let task = Task { try await f.a.files.fetch(offer, index: 0, destination: f.scratch.url("target")) }
        try await eventually { (f.a.files.active.first?.received ?? 0) > 0 }
        switch scenario {
        case 0: f.b.files.cancel(offer.id)
        case 1: f.a.files.cancel(offer.id)
        case 2: f.pair.b.disconnectCurrent()
        default: f.a.set(.off)
        }
        await #expect(throws: (any Error).self) { try await task.value }
        try await eventually { f.a.files.active.isEmpty && f.b.files.active.isEmpty && (try? f.scratch.names()) == ["large"] }
    }
}
