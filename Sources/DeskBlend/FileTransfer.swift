import CryptoKit
import Darwin
import Foundation

private let maxFileEntries = 100_000
private let maxPathDepth = 96

// Foundation can abbreviate /private/var back to /var. Keep the physical
// parent so O_NOFOLLOW_ANY works for temporary files and Finder destinations.
private func physicalParent(_ url: URL) throws -> URL {
    guard let path = realpath(url.deletingLastPathComponent().path, nil) else { throw TransferError.inaccessible }
    defer { free(path) }
    return URL(fileURLWithFileSystemRepresentation: path, isDirectory: true, relativeTo: nil)
}

/// A stable file identity matters even between checking a selection and
/// opening it. Never follow an alias introduced during a transfer.
struct FileStamp: Sendable, Equatable {
    let device: dev_t
    let inode: ino_t
    let directory: Bool
    let size: Int64
    let seconds: Int
    let nanos: Int

    init(_ url: URL, descriptor: Int32? = nil) throws {
        var info = stat()
        let result = if let descriptor { fstat(descriptor, &info) } else { lstat(url.path, &info) }
        guard result == 0 else { throw TransferError.inaccessible }
        let mode = info.st_mode & S_IFMT
        guard mode == S_IFREG || mode == S_IFDIR else { throw TransferError.inaccessible }
        device = info.st_dev
        inode = info.st_ino
        directory = mode == S_IFDIR
        size = directory ? 0 : info.st_size
        seconds = info.st_mtimespec.tv_sec
        nanos = info.st_mtimespec.tv_nsec
    }
    var modified: Date { Date(timeIntervalSince1970: Double(seconds) + Double(nanos) / 1e9) }
}

struct FileSource: Sendable {
    private struct Node: Sendable {
        let url: URL
        let entry: FileEntry
        let stamp: FileStamp
    }
    private var nodes = [Node]()
    private(set) var total: Int64 = 0
    var count: Int { nodes.count }

    @concurrent static func scan(_ url: URL, label: FileLabel, expected: FileStamp? = nil) async throws -> Self {
        guard url.isFileURL, FileLabel.safe(label.name), url.lastPathComponent == label.name else {
            throw TransferError.invalid
        }
        var source = Self()
        let root = try physicalParent(url).appendingPathComponent(label.name)
        let stamp = try FileStamp(root)
        guard expected == nil || stamp == expected, stamp.directory == label.directory else { throw TransferError.changed }
        try source.add(root, parts: [])
        return source
    }

    private mutating func add(_ url: URL, parts: [String]) throws {
        try Task.checkCancellation()
        guard count < maxFileEntries, parts.count <= maxPathDepth,
              url.path.utf8.count < PATH_MAX, FileLabel.safe(url.lastPathComponent) else { throw TransferError.tooBig }
        let stamp = try FileStamp(url)
        guard stamp.size >= 0, total <= Int64.max - stamp.size else { throw TransferError.tooBig }
        total += stamp.size
        let entry = FileEntry(parts: parts, size: stamp.directory ? nil : stamp.size, modified: stamp.modified)
        nodes.append(Node(url: url, entry: entry, stamp: stamp))
        if stamp.directory {
            let children = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
            for child in children { try add(child, parts: parts + [child.lastPathComponent]) }
        }
    }

    @concurrent func stream(entry: @Sendable (FileEntry) async throws -> Void,
                            bytes: @Sendable (Data) async throws -> Void) async throws -> Data {
        var hash = SHA256()
        for node in nodes {
            try Task.checkCancellation()
            guard try FileStamp(node.url) == node.stamp else { throw TransferError.changed }
            try await entry(node.entry)
            guard !node.stamp.directory else { continue }
            let fd = open(node.url.path, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { throw TransferError.inaccessible }
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? file.close() }
            guard try FileStamp(node.url, descriptor: fd) == node.stamp else { throw TransferError.changed }
            var remaining = node.stamp.size
            while remaining > 0 {
                try Task.checkCancellation()
                let count = Int(min(Int64(SharePacket.chunkSize), remaining))
                guard let chunk = try file.read(upToCount: count), !chunk.isEmpty else { throw TransferError.changed }
                hash.update(data: chunk)
                try await bytes(chunk)
                remaining -= Int64(chunk.count)
            }
            guard try FileStamp(node.url, descriptor: fd) == node.stamp else { throw TransferError.changed }
        }
        for node in nodes where node.stamp.directory {
            guard try FileStamp(node.url) == node.stamp else { throw TransferError.changed }
        }
        return Data(hash.finalize())
    }
}

/// Create every member below a private sibling of the user-selected target.
/// Only the final exclusive rename can make a completed root visible.
actor FileSink {
    private let destination: URL
    private let directory: Bool
    private let staging: URL
    private let root: URL
    private let total: Int64
    private let entries: Int
    private var created = 0
    private var received: Int64 = 0
    private var remaining: Int64 = 0
    private var current: FileHandle?
    private var dates: [(URL, Date)] = []
    private var directories = Set<[String]>()
    private var hash = SHA256()
    private var closed = true

    init(destination: URL, label: FileLabel, total: Int64, entries: Int) throws {
        guard destination.isFileURL, FileLabel.safe(destination.lastPathComponent),
              total >= 0, (1...maxFileEntries).contains(entries), label.directory || entries == 1 else {
            throw TransferError.invalid
        }
        let parent = try physicalParent(destination)
        self.destination = parent.appendingPathComponent(destination.lastPathComponent)
        self.directory = label.directory
        self.total = total
        self.entries = entries
        staging = parent.appendingPathComponent(".deskblend-\(UUID()).partial", isDirectory: true)
        root = staging.appendingPathComponent("item", isDirectory: directory)
        if let free = try? FileManager.default.attributesOfFileSystem(forPath: parent.path)[.systemFreeSize] as? NSNumber,
           total > free.int64Value { throw TransferError.disk }
        guard mkdir(staging.path, 0o700) == 0 else { throw TransferError.disk }
        closed = false
    }

    func append(_ entry: FileEntry) throws {
        guard !closed, remaining == 0, created < entries, entry.parts.count <= maxPathDepth,
              entry.parts.allSatisfy(FileLabel.safe) else { throw TransferError.invalid }
        if created == 0 {
            guard entry.parts.isEmpty, directory == (entry.size == nil) else { throw TransferError.invalid }
        } else {
            guard !entry.parts.isEmpty, directories.contains(Array(entry.parts.dropLast())) else { throw TransferError.invalid }
        }
        let path = entry.parts.reduce(root) { $0.appendingPathComponent($1) }
        if let size = entry.size {
            guard size >= 0, size <= total - received else { throw TransferError.invalid }
            let fd = open(path.path, O_CREAT | O_EXCL | O_NOFOLLOW_ANY | O_CLOEXEC | O_WRONLY, 0o600)
            guard fd >= 0 else { throw TransferError.disk }
            current = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            remaining = size
            if size == 0 { try closeFile() }
        } else {
            guard mkdir(path.path, 0o700) == 0 else { throw TransferError.disk }
            directories.insert(entry.parts)
        }
        if let modified = entry.modified, abs(modified.timeIntervalSince1970) < 1e11 {
            dates.append((path, modified))
        }
        created += 1
    }
    func write(_ bytes: Data) throws {
        guard !closed, let current, !bytes.isEmpty, bytes.count <= SharePacket.chunkSize,
              bytes.count <= remaining else { throw TransferError.invalid }
        try current.write(contentsOf: bytes)
        hash.update(data: bytes)
        received += Int64(bytes.count)
        remaining -= Int64(bytes.count)
        if remaining == 0 { try closeFile() }
    }
    private func closeFile() throws {
        try current?.close()
        current = nil
    }
    func commit(_ digest: Data) throws -> URL {
        guard !closed, current == nil, received == total, created == entries,
              Data(hash.finalize()) == digest else { throw TransferError.invalid }
        for (url, date) in dates.reversed() {
            try Task.checkCancellation()
            try? FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        }
        for number in 1...10_000 {
            try Task.checkCancellation()
            let new = number == 1 ? destination : alternate(number)
            if renamex_np(root.path, new.path, UInt32(RENAME_EXCL)) == 0 {
                closed = true
                try? FileManager.default.removeItem(at: staging)
                return new
            }
            guard errno == EEXIST || errno == ENOTEMPTY else { throw TransferError.disk }
        }
        throw TransferError.disk
    }
    private func alternate(_ n: Int) -> URL {
        let name = destination.lastPathComponent as NSString
        let ext = directory || name.pathExtension.isEmpty ? "" : "." + name.pathExtension
        let suffix = " \(n)" + (ext.utf8.count < 240 ? ext : "")
        var stem = directory ? name as String : name.deletingPathExtension
        while !stem.isEmpty && stem.utf8.count + suffix.utf8.count > 255 { stem.removeLast() }
        return destination.deletingLastPathComponent().appendingPathComponent(stem + suffix)
    }
    func cancel() {
        guard !closed else { return }
        closed = true
        try? closeFile()
        try? FileManager.default.removeItem(at: staging)
    }
    deinit {
        if !closed { try? FileManager.default.removeItem(at: staging) }
    }
}
