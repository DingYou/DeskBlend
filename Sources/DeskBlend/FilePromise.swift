import AppKit
import UniformTypeIdentifiers

/// Only display names and opaque selection IDs cross the network. A remote
/// request never supplies a source path or a destination directory.
struct FileLabel: Codable, Equatable, Sendable {
    let name: String
    let directory: Bool

    static func safe(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= 255 && name != "." && name != ".." &&
        !name.contains("/") && !name.contains("\0")
    }

    var type: UTType {
        if directory { return .folder }
        if let type = UTType(filenameExtension: (name as NSString).pathExtension),
           type.conforms(to: .data) { return type }
        return .data
    }
}

struct FileOffer: Codable, Equatable, Sendable {
    let id: UUID
    let items: [FileLabel]

    init(items: [FileLabel]) {
        id = UUID()
        self.items = items
    }
    var valid: Bool {
        (1...64).contains(items.count) && items.allSatisfy { FileLabel.safe($0.name) } &&
        ((try? JSONEncoder().encode(self).count) ?? Int.max) <= 24 * 1024
    }
}

struct SelectedFiles: Sendable {
    let offer: FileOffer
    let urls: [URL]
    let stamps: [FileStamp]

    init?(_ urls: [URL]) {
        guard (1...64).contains(urls.count) else { return nil }
        var labels: [FileLabel] = []
        var stamps: [FileStamp] = []
        for url in urls {
            guard url.isFileURL, url.path != "/", let stamp = try? FileStamp(url) else { return nil }
            stamps.append(stamp)
            labels.append(.init(name: url.lastPathComponent, directory: stamp.directory))
        }
        self.stamps = stamps
        offer = FileOffer(items: labels)
        guard offer.valid else { return nil }
        self.urls = urls
    }

    @MainActor static func read(_ board: NSPasteboard) -> Self? {
        guard let items = board.pasteboardItems, (1...64).contains(items.count),
              items.allSatisfy({ $0.types.contains(.fileURL) }),
              let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
              urls.count == items.count else { return nil }
        return Self(urls)
    }
}

@MainActor
final class DragSelection {
    private let board: NSPasteboard
    private var initial: Int?
    init(board: NSPasteboard = NSPasteboard(name: .drag)) { self.board = board }
    func pressed() { initial = board.changeCount }
    func released() { initial = nil }

    var held: Bool { initial != nil }
    func take(destination: NSPasteboard? = nil) -> SelectedFiles? {
        let current = destination ?? board
        let count = current.changeCount
        guard let initial, destination != nil || initial != count, let selection = SelectedFiles.read(current),
              current.changeCount == count else { return nil }
        released()
        return selection
    }
}

/// AppKit keeps only a weak reference to its delegate. Keep it on the
/// provider until the receiving app has actually redeemed the promise.
final class FilePromise: NSObject, NSFilePromiseProviderDelegate, Sendable {
    typealias Writer = @MainActor @Sendable (URL) async throws -> Void
    private let name: String
    private let writer: Writer

    private init(name: String, writer: @escaping Writer) {
        self.name = name
        self.writer = writer
    }

    @MainActor static func make(_ label: FileLabel, writer: @escaping Writer) -> NSFilePromiseProvider {
        let agent = FilePromise(name: label.name, writer: writer)
        let provider = NSFilePromiseProvider(fileType: label.type.identifier, delegate: agent)
        provider.userInfo = agent
        return provider
    }

    @MainActor func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        name
    }
    @MainActor func operationQueue(for filePromiseProvider: NSFilePromiseProvider) -> OperationQueue { .main }

    nonisolated func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, writePromiseTo url: URL) async throws {
        try await writer(url)
    }
}
