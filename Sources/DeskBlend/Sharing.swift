import AppKit
import Observation

@MainActor @Observable
final class Sharing {
    let link: ShareLink
    let files: FileTransfers
    let clipboard: ClipboardSync
    var transferringFiles: Bool { files.transferring || clipboard.receivingFiles }
    @ObservationIgnored var onReset: () -> Void = {}
    @ObservationIgnored var permitted: () -> Bool = { true }
    @ObservationIgnored private var active: ShareOptions = .off

    init(links: Connections, board: NSPasteboard? = nil) {
        link = ShareLink(links: links)
        files = FileTransfers(link: link)
        clipboard = ClipboardSync(link: link, files: files, board: board)
        link.changed = { [weak self] in
            guard let self else { return }
            let before = self.active, current = self.link.effective
            self.active = current
            if before.files && !current.files {
                self.onReset()
                self.files.reset()
            }
            if before.clipboard != current.clipboard { self.clipboard.reset() }
            else if before.files && !current.files { self.clipboard.clearFiles() }
            else if current.clipboard && !before.files && current.files { self.clipboard.enableFiles() }
        }
        link.receive = { [weak self] packet in
            guard let self else { return }
            switch packet {
            case .clipboard, .fetch, .finish:
                guard self.permitted() else { return }
            default: break
            }
            guard !self.clipboard.consume(packet) else { return }
            await self.files.receive(packet)
        }
    }
    func set(_ options: ShareOptions) { link.set(options) }
    func tick() {
        files.tick()
        clipboard.poll()
    }
}
