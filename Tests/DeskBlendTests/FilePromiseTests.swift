import AppKit
import Foundation
import Testing
@testable import DeskBlend

@Suite @MainActor struct FilePromiseTests {
    @Test func promiseWaitsForDropAndUsesDestinationChosenByAppKit() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let label = FileLabel(name: "试验.txt", directory: false)
        var requests = 0
        let provider = FilePromise.make(label) { url in
            requests += 1
            #expect(url.lastPathComponent == label.name)
            #expect(url.deletingLastPathComponent().standardizedFileURL.path == root.standardizedFileURL.path)
            try Data("从另一台 Mac 拖来".utf8).write(to: url, options: .withoutOverwriting)
        }
        #expect(board.writeObjects([provider]))
        let readers = try #require(board.readObjects(forClasses: [NSFilePromiseReceiver.self]) as? [NSFilePromiseReceiver])
        let reader = try #require(readers.first)
        #expect(requests == 0)
        #expect(reader.fileTypes == [label.type.identifier])
        // NSFilePromiseReceiver may only redeem during a live drag destination
        // callback. Exercise the provider contract without a global drag.
        let received = root.appendingPathComponent(label.name)
        let delegate = try #require(provider.delegate)
        #expect(delegate.filePromiseProvider(provider, fileNameForType: provider.fileType) == label.name)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            delegate.filePromiseProvider(provider, writePromiseTo: received) { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume() }
            }
        }
        #expect(requests == 1)
        #expect(try String(contentsOf: received, encoding: .utf8) == "从另一台 Mac 拖来")
    }

    @Test func nativeDragDestinationHasItsOwnCurrentPasteboard() throws {
        let board = NSPasteboard.withUniqueName(), native = NSPasteboard.withUniqueName()
        let s = try ScratchSpace()
        defer { board.releaseGlobally(); native.releaseGlobally(); s.remove() }
        let file = s.url("drop.txt")
        try Data([1]).write(to: file)
        native.clearContents()
        #expect(native.writeObjects([file as NSURL]))
        let source = DragSelection(board: board)
        #expect(source.take(destination: native) == nil)
        source.pressed()
        #expect(source.take(destination: native)?.urls.first?.lastPathComponent == "drop.txt")
        #expect(source.take(destination: native) == nil)
    }

    @Test func edgeTargetsAreLimitedToActiveSeamsAndUseAppKitCoordinates() throws {
        var layout = SessionFixture.desk
        let right = CGPoint(x: 1199, y: 500)
        let target = try #require(DragEdge.target(at: right, layout: layout, mainHeight: 800))
        #expect(target.contains(.init(x: 1199, y: 300)) && target.width <= 6)
        #expect(DragEdge.target(at: .init(x: 900, y: 420), layout: layout, mainHeight: 800) == nil)
        layout.settings.disabled = Set(layout.segments.map(\.edge))
        #expect(DragEdge.target(at: right, layout: layout, mainHeight: 800) == nil)
        for side in Side.allCases {
            let layout = DisplayLayout.arrange(local: [Monitor("src", -500, -200, 500, 500)],
                                               remote: [Monitor("dst", 0, 0, 400, 600)], side: side)
            let seam = try #require(layout.segments.first)
            let p = side.point(axis: seam.boundary - side.sign, along: (seam.low + seam.high) / 2)
            let target = try #require(DragEdge.target(at: p, layout: layout, mainHeight: 800))
            #expect(target.contains(CGPoint(x: p.x, y: 800 - p.y)))
            let rect = NativeFileDrag.originRect(at: p, mainHeight: 800)
            #expect(rect.midX == p.x && rect.midY == 800 - p.y)
        }
    }

    @Test func fileNamesAndSelectionAreBounded() {
        for name in ["", ".", "..", "a/b", "/tmp", "a\0b", String(repeating: "a", count: 256)] {
            #expect(!FileLabel.safe(name))
        }
        #expect(FileLabel.safe("文稿 1.txt"))
        #expect(!FileOffer(items: []).valid)
        #expect(!FileOffer(items: [.init(name: "../a", directory: false)]).valid)
        #expect(!FileOffer(items: Array(repeating: .init(name: "a", directory: true), count: 65)).valid)
    }

    @Test func dragRequiresNewFileURLsForCurrentMousePress() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data("fixture".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let source = DragSelection(board: board)
        #expect(board.writeObjects([url as NSURL]))
        source.pressed()
        #expect(source.take() == nil)
        board.clearContents()
        board.setString("文本选区", forType: .string)
        #expect(source.take() == nil)
        board.clearContents()
        #expect(board.writeObjects([url as NSURL]))
        let result = try #require(source.take())
        #expect(result.offer.items == [.init(name: url.lastPathComponent, directory: false)])
        #expect(source.take() == nil)
        source.pressed()
        source.released()
        board.clearContents()
        #expect(board.writeObjects([url as NSURL]))
        #expect(source.take() == nil)
    }
}
