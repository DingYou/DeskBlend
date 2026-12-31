import AppKit

/// Only display names and opaque selection IDs cross the network. A remote
/// request never supplies a source path or a destination directory.
struct FileLabel: Codable, Equatable, Sendable {
    let name: String
    let directory: Bool

    static func safe(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= 255 && name != "." && name != ".." &&
        !name.contains("/") && !name.contains("\0")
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
