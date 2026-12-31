import CryptoKit
import Darwin
import Foundation
import Testing
@testable import DeskBlend

struct ScratchSpace {
    let root: URL
    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("db-test-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    }
    func remove() { try? FileManager.default.removeItem(at: root) }
    func url(_ name: String) -> URL { root.appendingPathComponent(name) }
    func names() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: root.path).sorted() }
}

@Suite struct FileTransferTests {
    @Test func fileNamesAndSelectionAreBounded() {
        for name in ["", ".", "..", "a/b", "/tmp", "a\0b", String(repeating: "a", count: 256)] {
            #expect(!FileLabel.safe(name))
        }
        #expect(FileLabel.safe("文稿 1.txt"))
        #expect(!FileOffer(items: []).valid)
        #expect(!FileOffer(items: [.init(name: "../a", directory: false)]).valid)
        #expect(!FileOffer(items: Array(repeating: .init(name: "a", directory: true), count: 65)).valid)
    }

    @Test func streamsAndCommitsOnceWithoutOverwriting() async throws {
        let s = try ScratchSpace()
        defer { s.remove() }
        let data = Data(repeating: 17, count: 500_123)
        let file = s.url("旅行笔记.md")
        try data.write(to: file)
        let label = FileLabel(name: file.lastPathComponent, directory: false)
        let plan = try await FileSource.scan(file, label: label)
        #expect(plan.total == 500_123 && plan.count == 1)
        let sink = try FileSink(destination: file, label: label, total: plan.total, entries: plan.count)
        let digest = try await plan.stream { entry in try await sink.append(entry) } bytes: { bytes in
            #expect(bytes.count <= SharePacket.chunkSize)
            try await sink.write(bytes)
        }
        #expect(digest == Data(SHA256.hash(data: data)))
        #expect(!FileManager.default.fileExists(atPath: s.url("旅行笔记 2.md").path))
        let result = try await sink.commit(digest)
        #expect(result.lastPathComponent == "旅行笔记 2.md")
        #expect(try Data(contentsOf: result) == data)
        #expect(try Data(contentsOf: file) == data)
        await sink.cancel()
        #expect(try s.names().count == 2)
    }

    @Test func nestedDirectoriesEmptyFilesAndNoSymlinkTraversal() async throws {
        let s = try ScratchSpace()
        defer { s.remove() }
        let file = s.url("文件夹")
        try FileManager.default.createDirectory(at: s.url("文件夹/空/empty"), withIntermediateDirectories: true)
        try Data().write(to: s.url("文件夹/空/zero.dat"))
        try Data("hello".utf8).write(to: s.url("文件夹/中文"))
        let label = FileLabel(name: "文件夹", directory: true)
        let plan = try await FileSource.scan(file, label: label)
        let sink = try FileSink(destination: file, label: label, total: plan.total, entries: plan.count)
        let digest = try await plan.stream { try await sink.append($0) } bytes: { try await sink.write($0) }
        _ = try await sink.commit(digest)
        #expect(try Data(contentsOf: s.url("文件夹 2/中文")) == Data("hello".utf8))
        #expect(try Data(contentsOf: s.url("文件夹 2/空/zero.dat")).isEmpty)
        #expect(FileManager.default.fileExists(atPath: s.url("文件夹 2/空/empty").path))
        try FileManager.default.createSymbolicLink(at: s.url("文件夹/链接"), withDestinationURL: s.root)
        await #expect(throws: (any Error).self) { try await FileSource.scan(file, label: label) }
    }

    @Test func deepestAllowedDirectoryCanBeScannedReceivedAndCleanedUp() async throws {
        let s = try ScratchSpace()
        defer { s.remove() }
        let label = FileLabel(name: "root", directory: true)
        let path = Array(repeating: "d", count: 96).joined(separator: "/")
        let deepest = s.url("root/" + path)
        try FileManager.default.createDirectory(at: deepest, withIntermediateDirectories: true)
        let plan = try await FileSource.scan(s.url("root"), label: label)
        try #require(plan.count == 97)
        let parent = try TransferDirectory(opening: s.root)
        let folder = try TransferDirectory(creating: "batch", in: parent)
        let target = try FileDestination(folder.url.appendingPathComponent("copy"), in: folder)
        let sink = try FileSink(target: target, label: label, total: plan.total, entries: plan.count)
        let hash = try await plan.stream { try await sink.append($0) } bytes: { try await sink.write($0) }
        let result = try await sink.commit(hash)
        #expect(FileManager.default.fileExists(atPath: result.appendingPathComponent(path).path))
        folder.removeBatch()
        #expect(try s.names() == ["root"])
        try Data().write(to: deepest.appendingPathComponent("too-deep"))
        await #expect(throws: TransferError.tooBig) { try await FileSource.scan(s.url("root"), label: label) }
    }

    @Test func commitPreservesTimesAndSkipsAnExistingDestinationLink() async throws {
        let s = try ScratchSpace()
        defer { s.remove() }
        let original = s.url("original")
        try Data([9]).write(to: original)
        let target = s.url("folder")
        try FileManager.default.createSymbolicLink(at: target, withDestinationURL: original)
        let sink = try FileSink(destination: target, label: .init(name: "folder", directory: true), total: 1, entries: 2)
        try await sink.append(.init(parts: [], size: nil, modified: Date(timeIntervalSince1970: 1000)))
        try await sink.append(.init(parts: ["child"], size: 1, modified: Date(timeIntervalSince1970: 1234)))
        try await sink.write(Data([3]))
        let result = try await sink.commit(Data(SHA256.hash(data: Data([3]))))
        #expect(result.lastPathComponent == "folder 2")
        #expect(try FileStamp(result).seconds == 1000)
        #expect(try FileStamp(result.appendingPathComponent("child")).seconds == 1234)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: target.path) == original.path)
        #expect(try Data(contentsOf: original) == Data([9]))
    }

    @Test func closingClipboardBatchBeforeCommitCleansTheLastPartial() async throws {
        let s = try ScratchSpace()
        defer { s.remove() }
        let parent = try TransferDirectory(opening: s.root)
        let folder = try TransferDirectory(creating: "batch", in: parent)
        let file = try FileDestination(folder.url.appendingPathComponent("copy"), in: folder)
        let sink = try FileSink(target: file, label: .init(name: "copy", directory: false), total: 0, entries: 1)
        try await sink.append(.init(parts: [], size: 0, modified: nil))
        folder.removeBatch()
        await #expect(throws: TransferError.cancelled) { try await sink.commit(Data(SHA256.hash(data: Data()))) }
        await sink.cancel()
        #expect(try s.names().isEmpty)
    }

    @Test func rejectsTraversalOversizeMismatchAndIncompleteTransfers() async throws {
        let s = try ScratchSpace()
        defer { s.remove() }
        let label = FileLabel(name: "dir", directory: true)
        for path in [["..","outside"], ["/tmp/a"], ["missing","x"], ["."], ["dir\u{0}suffix"], []] {
            let sink = try FileSink(destination: s.url("dir"), label: label, total: 2, entries: 2)
            try await sink.append(.init(parts: [], size: nil, modified: nil))
            await #expect(throws: (any Error).self) {
                try await sink.append(.init(parts: path, size: 2, modified: nil))
            }
            await sink.cancel()
            #expect(try s.names().isEmpty)
        }
        let sink = try FileSink(destination: s.url("a"), label: .init(name: "a", directory: false), total: 3, entries: 1)
        try await sink.append(.init(parts: [], size: 3, modified: nil))
        await #expect(throws: (any Error).self) { try await sink.write(Data([1, 2, 3, 4])) }
        try await sink.write(Data([1, 2]))
        await #expect(throws: TransferError.invalid) { try await sink.commit(Data(SHA256.hash(data: Data([1, 2])))) }
        try await sink.write(Data([3]))
        await #expect(throws: TransferError.invalid) { try await sink.commit(Data(repeating: 0, count: 32)) }
        await sink.cancel()
        #expect(try s.names().isEmpty)
    }

    @Test func changedAfterPlanningCannotBeRead() async throws {
        let s = try ScratchSpace()
        defer { s.remove() }
        try Data([1,2,3]).write(to: s.url("a"))
        let plan = try await FileSource.scan(s.url("a"), label: .init(name: "a", directory: false))
        try Data([4,5,6]).write(to: s.url("a"), options: .atomic)
        await #expect(throws: (any Error).self) {
            try await plan.stream { _ in } bytes: { _ in Issue.record("replaced source was read") }
        }
    }

    @Test func sourceStopsWhenItsParentIsReplaced() async throws {
        let s = try ScratchSpace()
        defer { s.remove() }
        let parent = s.url("source")
        let outside = s.url("outside")
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
        try Data("original".utf8).write(to: parent.appendingPathComponent("a"))
        try Data("outside".utf8).write(to: outside.appendingPathComponent("a"))

        let plan = try await FileSource.scan(parent.appendingPathComponent("a"), label: .init(name: "a", directory: false))
        try FileManager.default.moveItem(at: parent, to: s.url("source-original"))
        try FileManager.default.createSymbolicLink(at: parent, withDestinationURL: outside)
        await #expect(throws: TransferError.changed) {
            _ = try await plan.stream { _ in Issue.record("unexpected entry") } bytes: { _ in Issue.record("unexpected bytes") }
        }
    }

    @Test func directoryReplacedDuringStreamingDoesNotExposeChildEntries() async throws {
        let s = try ScratchSpace()
        defer { s.remove() }
        let folder = s.url("folder"), moved = s.url("moved")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try Data([1]).write(to: folder.appendingPathComponent("private"))
        let plan = try await FileSource.scan(folder, label: .init(name: "folder", directory: true))
        await #expect(throws: TransferError.changed) {
            _ = try await plan.stream { entry in
                guard entry.parts.isEmpty else { Issue.record("child sent after replacement"); return }
                try FileManager.default.moveItem(at: folder, to: moved)
                try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: moved)
            } bytes: { _ in Issue.record("read through a link") }
        }
    }

    @Test func specialFilesAreRejectedDuringScan() async throws {
        let s = try ScratchSpace()
        defer { s.remove() }
        try #require(mkfifo(s.url("pipe").path, 0o600) == 0)
        await #expect(throws: TransferError.inaccessible) {
            try await FileSource.scan(s.url("pipe"), label: .init(name: "pipe", directory: false))
        }
    }

    @Test func sinkDoesNotFollowReplacedParent() async throws {
        let s = try ScratchSpace()
        defer { s.remove() }
        let parent = s.url("target")
        let outside = s.url("outside")
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
        let destination = parent.appendingPathComponent("payload.bin")
        let label = FileLabel(name: "payload.bin", directory: false)
        let sink = try FileSink(destination: destination, label: label, total: 3, entries: 1)

        try FileManager.default.moveItem(at: parent, to: s.url("target-original"))
        try FileManager.default.createSymbolicLink(at: parent, withDestinationURL: outside)
        try await sink.append(.init(parts: [], size: 3, modified: nil))
        try await sink.write(Data([1, 2, 3]))
        await #expect(throws: TransferError.disk) {
            _ = try await sink.commit(Data(SHA256.hash(data: Data([1, 2, 3]))))
        }
        await sink.cancel()
        for folder in [outside, s.url("target-original")] {
            #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
        }
    }

    @Test func cancellationDoesNotRemoveAReplacementStagingDirectory() async throws {
        let s = try ScratchSpace()
        defer { s.remove() }
        let sink = try FileSink(destination: s.url("a"), label: .init(name: "a", directory: false), total: 0, entries: 1)
        try await sink.append(.init(parts: [], size: 0, modified: nil))
        let staging = s.url(try #require(s.names().first))
        try FileManager.default.moveItem(at: staging, to: s.url("original"))
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false)
        let foreign = staging.appendingPathComponent("item")
        try Data([9]).write(to: foreign)
        await sink.cancel()
        #expect(try Data(contentsOf: foreign) == Data([9]))
        #expect(try FileManager.default.contentsOfDirectory(atPath: s.url("original").path).isEmpty)
    }

    @Test(arguments: [false, true])
    func stagedParentMustStillBeTheCreatedDirectory(link: Bool) async throws {
        let s = try ScratchSpace()
        defer { s.remove() }
        let sink = try FileSink(destination: s.url("a"), label: .init(name: "a", directory: true), total: 0, entries: 2)
        try await sink.append(.init(parts: [], size: nil, modified: nil))
        let root = s.url(try #require(s.names().first)).appendingPathComponent("item")
        try FileManager.default.moveItem(at: root, to: s.url("previous"))
        if link {
            try FileManager.default.createSymbolicLink(at: root, withDestinationURL: s.url("previous"))
        } else {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        }
        await #expect(throws: TransferError.disk) {
            try await sink.append(.init(parts: ["subdir"], size: nil, modified: nil))
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
        let foreign = root.appendingPathComponent("unrelated")
        try Data([7]).write(to: foreign)
        await sink.cancel()
        #expect(try Data(contentsOf: foreign) == Data([7]))
    }

    @Test func unexpectedStagingContentsAreNotPublishedOrRemoved() async throws {
        let s = try ScratchSpace()
        defer { s.remove() }
        let sink = try FileSink(destination: s.url("a"), label: .init(name: "a", directory: true), total: 0, entries: 3)
        try await sink.append(.init(parts: [], size: nil, modified: nil))
        try await sink.append(.init(parts: ["sub"], size: nil, modified: nil))
        try await sink.append(.init(parts: ["sub", "owned"], size: 0, modified: nil))
        let folder = s.url(try #require(s.names().first)).appendingPathComponent("item/sub")
        let foreign = folder.appendingPathComponent("unrelated")
        try Data([8]).write(to: foreign)
        await #expect(throws: TransferError.disk) { try await sink.commit(Data(SHA256.hash(data: Data()))) }
        await sink.cancel()
        #expect(!FileManager.default.fileExists(atPath: s.url("a").path))
        #expect(try Data(contentsOf: foreign) == Data([8]))
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("owned").path))
    }

    @Test func replacedStagedFileIsNeverPublishedOrRetimed() async throws {
        let s = try ScratchSpace()
        defer { s.remove() }
        let sink = try FileSink(destination: s.url("a"), label: .init(name: "a", directory: false), total: 0, entries: 1)
        try await sink.append(.init(parts: [], size: 0, modified: Date(timeIntervalSince1970: 123)))
        let root = s.url(try #require(s.names().first)).appendingPathComponent("item")
        let other = s.url("other")
        try Data([42]).write(to: other)
        let original = try FileStamp(other)
        try FileManager.default.removeItem(at: root)
        try FileManager.default.createSymbolicLink(at: root, withDestinationURL: other)
        await #expect(throws: TransferError.disk) { try await sink.commit(Data(SHA256.hash(data: Data()))) }
        await sink.cancel()
        #expect(!FileManager.default.fileExists(atPath: s.url("a").path))
        #expect(try FileStamp(other) == original)
    }
}
