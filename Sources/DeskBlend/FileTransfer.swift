import CryptoKit
import Darwin
import Foundation
import Synchronization

private let maxFileEntries = 100_000
private let maxPathDepth = 96
private let directoryFlags = O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY

/// Compare the full stamp for source data, but only identity for a directory
/// whose contents we are actively populating.
struct FileStamp: Sendable, Equatable {
    struct Identity: Hashable, Sendable {
        let device: dev_t
        let inode: ino_t
        let directory: Bool
    }
    let identity: Identity
    var directory: Bool { identity.directory }
    let size: Int64
    let seconds: Int
    let nanos: Int

    init(_ url: URL) throws {
        try self.init(in: AT_FDCWD, path: url.path, flags: AT_SYMLINK_NOFOLLOW)
    }
    fileprivate init(in parent: Int32, path: String, flags: Int32 = AT_SYMLINK_NOFOLLOW_ANY) throws {
        var info = stat()
        guard fstatat(parent, path, &info, flags) == 0 else { throw TransferError.inaccessible }
        try self.init(info)
    }
    fileprivate init(fd: Int32) throws {
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw TransferError.inaccessible }
        try self.init(info)
    }
    private init(_ info: stat) throws {
        let mode = info.st_mode & S_IFMT
        guard mode == S_IFREG || mode == S_IFDIR else { throw TransferError.inaccessible }
        identity = Identity(device: info.st_dev, inode: info.st_ino, directory: mode == S_IFDIR)
        size = identity.directory ? 0 : info.st_size
        seconds = info.st_mtimespec.tv_sec
        nanos = info.st_mtimespec.tv_nsec
    }
    fileprivate func identifies(_ other: Self?) -> Bool {
        identity == other?.identity
    }
    var modified: Date { Date(timeIntervalSince1970: Double(seconds) + Double(nanos) / 1e9) }
}

/// fdopendir owns the descriptor. Keep one cursor per level on the heap so
/// neither scanning nor cleanup consumes a worker thread's stack on deep trees.
private final class DirectoryCursor {
    let name: String
    let stamp: FileStamp
    private let stream: UnsafeMutablePointer<DIR>
    var fd: Int32 { dirfd(stream) }

    init(in parent: Int32, name: String = ".") throws {
        let fd = openat(parent, name, directoryFlags)
        guard fd >= 0 else { throw TransferError.inaccessible }
        guard let stamp = try? FileStamp(fd: fd), let stream = fdopendir(fd) else {
            close(fd)
            throw TransferError.inaccessible
        }
        self.name = name
        self.stamp = stamp
        self.stream = stream
    }
    deinit { closedir(stream) }

    func next() throws -> String? {
        while true {
            errno = 0
            guard let entry = readdir(stream) else {
                if errno != 0 { throw TransferError.inaccessible }
                return nil
            }
            let count = Int(entry.pointee.d_namlen)
            let name = withUnsafeBytes(of: entry.pointee.d_name) { String(bytes: $0.prefix(count), encoding: .utf8) }
            guard let name else { throw TransferError.inaccessible }
            if name != "." && name != ".." { return name }
        }
    }
}

/// Resolve system aliases such as /var once. All changes, including cleanup,
/// are relative to open directories, even across network or clipboard waits.
final class TransferDirectory: Sendable {
    let url: URL
    fileprivate let fd: Int32
    private let stamp: FileStamp
    private let owner: TransferDirectory?
    // A clipboard reset can race the final commit or cancellation of a file.
    // nil means no further files may be published into this batch.
    private let received = Mutex<Set<FileStamp.Identity>?>([])

    init(opening url: URL) throws {
        guard let path = realpath(url.path, nil) else { throw TransferError.inaccessible }
        defer { free(path) }
        let directory = open(path, directoryFlags)
        guard directory >= 0 else { throw TransferError.inaccessible }
        do { stamp = try FileStamp(fd: directory) }
        catch { close(directory); throw error }
        self.url = URL(fileURLWithFileSystemRepresentation: path, isDirectory: true, relativeTo: nil)
        fd = directory
        owner = nil
    }

    init(creating name: String, in parent: TransferDirectory) throws {
        guard FileLabel.safe(name), parent.isCurrent, mkdirat(parent.fd, name, 0o700) == 0,
              let created = try? FileStamp(in: parent.fd, path: name), created.directory else { throw TransferError.disk }
        let directory = openat(parent.fd, name, directoryFlags)
        guard directory >= 0, created.identifies(try? FileStamp(fd: directory)) else {
            if directory >= 0 { close(directory) }
            if created.identifies(try? FileStamp(in: parent.fd, path: name)) {
                _ = unlinkat(parent.fd, name, AT_REMOVEDIR)
            }
            throw TransferError.disk
        }
        url = parent.url.appendingPathComponent(name, isDirectory: true)
        fd = directory
        stamp = created
        owner = parent
    }
    deinit { close(fd) }

    var isCurrent: Bool { stamp.identifies(try? FileStamp(in: AT_FDCWD, path: url.path)) }

    fileprivate func removeIfEmpty() {
        guard let owner, stamp.identifies(try? FileStamp(in: owner.fd, path: url.lastPathComponent)) else { return }
        _ = unlinkat(owner.fd, url.lastPathComponent, AT_REMOVEDIR)
        if owner.owner != nil, owner.received.withLock({ $0 == nil }) { owner.removeIfEmpty() }
    }

    fileprivate func publish(from staging: TransferDirectory, name: String,
                             members: () -> Set<FileStamp.Identity>) throws -> Bool {
        try received.withLock { items in
            guard items != nil else { throw TransferError.cancelled }
            if renameatx_np(staging.fd, "item", fd, name, UInt32(RENAME_EXCL | RENAME_NOFOLLOW_ANY)) != 0 {
                if errno == EEXIST || errno == ENOTEMPTY { return false }
                throw TransferError.disk
            }
            if owner != nil { items?.formUnion(members()) }
            return true
        }
    }

    func removeBatch() {
        guard owner != nil else { return }
        let items = received.withLock { items in
            defer { items = nil }
            return items
        }
        if let items { remove(items) }
    }

    /// Never descend into, or unlink, an unrelated item swapped into a private folder.
    fileprivate func remove(_ owned: Set<FileStamp.Identity>) {
        guard owner != nil else { return }
        defer { removeIfEmpty() }
        guard !owned.isEmpty, let root = try? DirectoryCursor(in: fd) else { return }
        var stack = [root]
        while let cursor = stack.last {
            guard let name = try? cursor.next() else {
                stack.removeLast()
                if let parent = stack.last, cursor.stamp.identifies(try? FileStamp(in: parent.fd, path: cursor.name)) {
                    _ = unlinkat(parent.fd, cursor.name, AT_REMOVEDIR)
                }
                continue
            }
            guard let entry = try? FileStamp(in: cursor.fd, path: name), owned.contains(entry.identity) else { continue }
            if !entry.directory {
                _ = unlinkat(cursor.fd, name, 0)
            } else if stack.count < maxPathDepth + 2,
                      let child = try? DirectoryCursor(in: cursor.fd, name: name), entry.identifies(child.stamp) {
                stack.append(child)
            }
        }
    }
}

struct FileSource: Sendable {
    private struct Node: Sendable {
        let path: String
        let entry: FileEntry
        let stamp: FileStamp
    }
    private let parent: TransferDirectory
    private var nodes = [Node]()
    private(set) var total: Int64 = 0
    var count: Int { nodes.count }

    @concurrent static func scan(_ url: URL, label: FileLabel, expected: FileStamp? = nil) async throws -> Self {
        guard url.isFileURL, FileLabel.safe(label.name), url.lastPathComponent == label.name else {
            throw TransferError.invalid
        }
        let parent = try TransferDirectory(opening: url.deletingLastPathComponent())
        let stamp = try FileStamp(in: parent.fd, path: label.name)
        guard expected == nil || stamp == expected, stamp.directory == label.directory else { throw TransferError.changed }
        var source = Self(parent: parent)
        let root = try source.add(path: label.name, parts: [], stamp: stamp)
        guard stamp.directory else { return source }
        var stack = [(root, try DirectoryCursor(in: parent.fd, name: label.name))]
        while let (node, cursor) = stack.last {
            try Task.checkCancellation()
            guard cursor.stamp == node.stamp else { throw TransferError.changed }
            guard let child = try cursor.next() else {
                guard try FileStamp(fd: cursor.fd) == node.stamp else { throw TransferError.changed }
                stack.removeLast()
                continue
            }
            guard FileLabel.safe(child) else { throw TransferError.tooBig }
            let next = try source.add(path: node.path + "/" + child, parts: node.entry.parts + [child],
                                      stamp: FileStamp(in: cursor.fd, path: child))
            if next.stamp.directory { stack.append((next, try DirectoryCursor(in: cursor.fd, name: child))) }
        }
        return source
    }

    private mutating func add(path: String, parts: [String], stamp: FileStamp) throws -> Node {
        try Task.checkCancellation()
        guard count < maxFileEntries, parts.count <= maxPathDepth,
              parent.url.path.utf8.count + 1 + path.utf8.count < PATH_MAX,
              stamp.size >= 0, total <= Int64.max - stamp.size else { throw TransferError.tooBig }
        total += stamp.size
        let entry = FileEntry(parts: parts, size: stamp.directory ? nil : stamp.size, modified: stamp.modified)
        let node = Node(path: path, entry: entry, stamp: stamp)
        nodes.append(node)
        return node
    }

    @concurrent func stream(entry: @Sendable (FileEntry) async throws -> Void,
                            bytes: @Sendable (Data) async throws -> Void) async throws -> Data {
        var hash = SHA256()
        for node in nodes {
            try Task.checkCancellation()
            guard parent.isCurrent, (try? FileStamp(in: parent.fd, path: node.path)) == node.stamp else {
                throw TransferError.changed
            }
            try await entry(node.entry)
            guard !node.stamp.directory else { continue }
            let fd = openat(parent.fd, node.path, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { throw TransferError.changed }
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? file.close() }
            guard parent.isCurrent, try FileStamp(fd: fd) == node.stamp else { throw TransferError.changed }
            var remaining = node.stamp.size
            while remaining > 0 {
                try Task.checkCancellation()
                let count = Int(min(Int64(SharePacket.chunkSize), remaining))
                guard let chunk = try file.read(upToCount: count), !chunk.isEmpty else { throw TransferError.changed }
                hash.update(data: chunk)
                try await bytes(chunk)
                remaining -= Int64(chunk.count)
            }
            guard try FileStamp(fd: fd) == node.stamp else { throw TransferError.changed }
        }
        guard parent.isCurrent else { throw TransferError.changed }
        for node in nodes where node.stamp.directory {
            try Task.checkCancellation()
            guard (try? FileStamp(in: parent.fd, path: node.path)) == node.stamp else { throw TransferError.changed }
        }
        return Data(hash.finalize())
    }
}

/// Capture the destination before requesting the remote plan.
struct FileDestination: Sendable {
    let parent: TransferDirectory
    let name: String

    init(_ url: URL, in folder: TransferDirectory? = nil) throws {
        guard url.isFileURL, FileLabel.safe(url.lastPathComponent) else { throw TransferError.invalid }
        let base = url.deletingLastPathComponent()
        if let folder {
            guard base.path == folder.url.path, folder.isCurrent else { throw TransferError.disk }
            parent = folder
        } else {
            parent = try TransferDirectory(opening: base)
        }
        name = url.lastPathComponent
    }
}

/// Create every member below a private sibling of the user-selected target.
/// Only the final exclusive rename can make a completed root visible.
actor FileSink {
    private struct Member {
        let path: String
        var stamp: FileStamp
        let modified: Date?
    }
    private let destination: FileDestination
    private let directory: Bool
    private let staging: TransferDirectory
    private let total: Int64
    private let entries: Int
    private var received: Int64 = 0
    private var remaining: Int64 = 0
    private var current: FileHandle?
    private var members: [Member] = []
    private var directories = [String: (stamp: FileStamp, children: Int)]()
    private var owned: Set<FileStamp.Identity> { Set(members.lazy.map { $0.stamp.identity }) }
    private var hash = SHA256()
    private var closed = true

    init(destination: URL, label: FileLabel, total: Int64, entries: Int) throws {
        try self.init(target: FileDestination(destination), label: label, total: total, entries: entries)
    }

    init(target: FileDestination, label: FileLabel, total: Int64, entries: Int) throws {
        guard total >= 0, (1...maxFileEntries).contains(entries), label.directory || entries == 1 else {
            throw TransferError.invalid
        }
        var volume = statfs()
        if fstatfs(target.parent.fd, &volume) == 0, volume.f_bsize > 0 {
            let blocks = (UInt64(total) + UInt64(volume.f_bsize) - 1) / UInt64(volume.f_bsize)
            if blocks > volume.f_bavail { throw TransferError.disk }
        }
        destination = target
        directory = label.directory
        self.total = total
        self.entries = entries
        staging = try TransferDirectory(creating: ".deskblend-\(UUID()).partial", in: target.parent)
        closed = false
    }

    func append(_ entry: FileEntry) throws {
        guard !closed, remaining == 0, members.count < entries, entry.parts.count <= maxPathDepth,
              entry.parts.allSatisfy(FileLabel.safe) else { throw TransferError.invalid }
        let path: String, name: String, base: Int32
        let parent: String?
        if members.isEmpty {
            guard entry.parts.isEmpty, directory == (entry.size == nil) else { throw TransferError.invalid }
            parent = nil
            path = "item"
            name = path
            base = staging.fd
        } else {
            guard let last = entry.parts.last else { throw TransferError.invalid }
            let folder = (["item"] + entry.parts.dropLast()).joined(separator: "/")
            guard let expected = directories[folder] else { throw TransferError.invalid }
            parent = folder
            base = openat(staging.fd, folder, directoryFlags)
            guard base >= 0 else { throw TransferError.disk }
            guard expected.stamp.identifies(try? FileStamp(fd: base)) else { close(base); throw TransferError.disk }
            name = last
            path = folder + "/" + last
        }
        defer { if base != staging.fd { close(base) } }
        guard path.utf8.count < PATH_MAX else { throw TransferError.invalid }
        if let size = entry.size {
            guard size >= 0, size <= total - received else { throw TransferError.invalid }
            let fd = openat(base, name, O_CREAT | O_EXCL | O_NOFOLLOW_ANY | O_CLOEXEC | O_WRONLY, 0o600)
            guard fd >= 0 else { throw TransferError.disk }
            current = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            guard let stamp = try? FileStamp(fd: fd) else { throw TransferError.disk }
            members.append(Member(path: path, stamp: stamp, modified: entry.modified))
            remaining = size
            if size == 0 { try closeFile() }
        } else {
            guard mkdirat(base, name, 0o700) == 0,
                  let stamp = try? FileStamp(in: base, path: name), stamp.directory else { throw TransferError.disk }
            directories[path] = (stamp, 0)
            members.append(Member(path: path, stamp: stamp, modified: entry.modified))
        }
        if let parent { directories[parent]?.children += 1 }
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
        guard let current, let stamp = try? FileStamp(fd: current.fileDescriptor) else { throw TransferError.disk }
        members[members.count - 1].stamp = stamp
        try current.close()
        self.current = nil
    }

    private func validate(_ member: Member) throws {
        let flags = O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY
        let fd = openat(staging.fd, member.path, flags | (member.stamp.directory ? O_DIRECTORY : 0))
        guard fd >= 0 else { throw TransferError.disk }
        defer { close(fd) }
        guard let current = try? FileStamp(fd: fd),
              member.stamp.directory ? member.stamp.identifies(current) : member.stamp == current else {
            throw TransferError.disk
        }
        // Every expected member is checked separately. A count mismatch means
        // an extra item would ride along with the atomic directory rename.
        if member.stamp.directory {
            guard var count = directories[member.path]?.children else { throw TransferError.disk }
            let cursor = try DirectoryCursor(in: fd)
            while try cursor.next() != nil {
                try Task.checkCancellation()
                guard count > 0 else { throw TransferError.disk }
                count -= 1
            }
            guard count == 0 else { throw TransferError.disk }
        }
        guard let time = member.modified?.timeIntervalSince1970, abs(time) < 1e11 else { return }
        let seconds = floor(time)
        var times = [timespec(tv_sec: 0, tv_nsec: Int(UTIME_OMIT)),
                     timespec(tv_sec: Int(seconds), tv_nsec: Int((time - seconds) * 1e9))]
        _ = futimens(fd, &times)
    }

    func commit(_ digest: Data) throws -> URL {
        guard !closed, current == nil, received == total, members.count == entries,
              Data(hash.finalize()) == digest else { throw TransferError.invalid }
        for member in members.reversed() {
            try Task.checkCancellation()
            try validate(member)
        }
        let parent = destination.parent
        for number in 1...10_000 {
            try Task.checkCancellation()
            guard parent.isCurrent, staging.isCurrent else { throw TransferError.disk }
            let name = number == 1 ? destination.name : alternate(number)
            if try parent.publish(from: staging, name: name, members: { owned }) {
                closed = true
                staging.removeIfEmpty()
                return parent.url.appendingPathComponent(name)
            }
        }
        throw TransferError.disk
    }
    private func alternate(_ n: Int) -> String {
        let name = destination.name as NSString
        let ext = directory || name.pathExtension.isEmpty ? "" : "." + name.pathExtension
        let suffix = " \(n)" + (ext.utf8.count < 240 ? ext : "")
        var stem = directory ? name as String : name.deletingPathExtension
        while !stem.isEmpty && stem.utf8.count + suffix.utf8.count > 255 { stem.removeLast() }
        return stem + suffix
    }
    func cancel() {
        guard !closed else { return }
        closed = true
        try? current?.close()
        current = nil
        staging.remove(owned)
    }
    deinit {
        if !closed { staging.remove(Set(members.lazy.map { $0.stamp.identity })) }
    }
}
