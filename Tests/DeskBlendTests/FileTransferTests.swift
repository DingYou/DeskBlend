import CryptoKit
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
        await #expect(throws: (any Error).self) { try await sink.commit(Data(SHA256.hash(data: Data([1, 2])))) }
        try await sink.write(Data([3]))
        await #expect(throws: (any Error).self) { try await sink.commit(Data(repeating: 0, count: 32)) }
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
}
