import AppKit
import CoreGraphics
import UniformTypeIdentifiers

/// A short-lived, non-activating drag source. It never receives the drop.
/// Finder obtains the file promises through its normal dragging destination.
@MainActor
private final class DragOrigin: NSView {
    var pressed: ((NSEvent) -> Void)?
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { pressed?(event) }
}

@MainActor
final class NativeFileDrag: NSObject, FileDragging, NSDraggingSource {
    private let sharing: Sharing
    private let device: NativeInputDevice
    private let source = DragSelection()
    private var edge: NSPanel?
    private var prepared: (board: NSPasteboard, count: Int)?
    private var sessionNumber: Int?
    private var panel: NSPanel?
    private var offer: FileOffer?
    private var timeout: Task<Void, Never>?
    private var began = false
    private var pendingEnd = false
    private var released = false
    private var origin = CGPoint.zero
    private var tip = CGPoint.zero
    private var posted = CGPoint.zero
    var onError: (String) -> Void = { _ in }
    var enabled: Bool { sharing.link.effective.files }

    init(sharing: Sharing, device: NativeInputDevice) {
        self.sharing = sharing
        self.device = device
    }
    func pressed() {
        if enabled && panel == nil { source.pressed() }
    }
    func releasedButton() {
        source.released()
        prepared = nil
        edge?.orderOut(nil)
        edge = nil
    }
    func approach(_ point: CGPoint, layout: DisplayLayout) {
        guard source.held, panel == nil else { return }
        guard let height = NSScreen.screens.first?.frame.maxY,
              let frame = DragEdge.target(at: point, layout: layout, mainHeight: height) else {
            edge?.orderOut(nil)
            edge = nil
            return
        }
        guard frame != edge?.frame, NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.finder"
        else { return }
        edge?.orderOut(nil)
        edge = DragEdge.register(at: frame)
    }
    func prepare() -> FileOffer? {
        let native = (edge?.contentView as? DragEdge)?.board
        guard enabled, panel == nil, NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.finder",
              let files = source.take(destination: native) else { return nil }
        let board = native ?? NSPasteboard(name: .drag)
        prepared = (board, board.changeCount)
        return sharing.files.publish(files)
    }

    /// Cancel Finder's original drag only after peer acceptance. No move or
    /// delete operation is ever negotiated with the origin application.
    func releaseSource(at point: CGPoint) -> Bool {
        guard enabled, let prepared, prepared.count == prepared.board.changeCount,
              NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.finder" else { return false }
        defer { releasedButton() }
        return escape(at: point) && device.post(Self.button(false), at: point)
    }
    func discard(_ id: UUID) { sharing.files.cancel(id) }

    private static func button(_ down: Bool) -> InputFrame {
        .init(.button(index: 0, down: down, count: 1, pressure: down ? 1 : 0))
    }
    @discardableResult private func escape(at point: CGPoint) -> Bool {
        let down = device.post(.init(.key(code: 53, action: .down, keyboard: 0, repeated: false)), at: point)
        let up = device.post(.init(.key(code: 53, action: .up, keyboard: 0, repeated: false)), at: point)
        return down && up
    }
    static func originRect(at point: CGPoint, mainHeight: CGFloat) -> CGRect {
        CGRect(x: point.x - 24, y: mainHeight - point.y - 24, width: 48, height: 48)
    }

    func begin(_ offer: FileOffer, at point: CGPoint) -> Bool {
        guard enabled, panel == nil, offer.valid, let main = NSScreen.screens.first,
              Permissions.current().ready else { return false }
        let rect = Self.originRect(at: point, mainHeight: main.frame.maxY)
        let panel = DragEdge.makePanel(frame: rect)
        let pad = DragOrigin(frame: .init(origin: .zero, size: rect.size))
        panel.contentView = pad
        pad.pressed = { [weak self, weak pad] event in
            guard let self, let pad, self.offer?.id == offer.id, !self.began,
                  let cg = event.cgEvent, EventTap.isInjected(cg, marker: self.device.marker) else { return }
            self.startSession(view: pad, event: event, offer: offer)
        }
        panel.setFrame(rect, display: true)
        panel.orderFrontRegardless()
        let center = NSPoint(x: rect.midX, y: rect.midY)
        // Do not send a click if a system overlay took precedence.
        guard NSWindow.windowNumber(at: center, belowWindowWithWindowNumber: 0) == panel.windowNumber else {
            panel.orderOut(nil)
            onError("无法在当前屏幕开始拖动，请退出全屏遮罩后重试。")
            return false
        }
        self.panel = panel
        self.offer = offer
        origin = point
        tip = point
        posted = point
        guard device.post(Self.button(true), at: point) else { clear(); return false }
        armTimeout(1, id: offer.id)
        return true
    }
    static func items(for providers: [NSFilePromiseProvider], center: CGPoint) -> [NSDraggingItem] {
        providers.map { provider in
            let item = NSDraggingItem(pasteboardWriter: provider)
            let icon = NSWorkspace.shared.icon(for: .init(provider.fileType) ?? .data)
            let frame = CGRect(x: center.x - 17, y: center.y - 17, width: 34, height: 34)
            item.setDraggingFrame(frame, contents: icon)
            return item
        }
    }
    private func startSession(view: NSView, event: NSEvent, offer: FileOffer) {
        let providers = sharing.files.providers(for: offer)
        guard !providers.isEmpty else { cancel(); return }
        let items = Self.items(for: providers, center: view.convert(event.locationInWindow, from: nil))
        began = true
        panel?.ignoresMouseEvents = true
        armTimeout(120, id: offer.id)
        let session = view.beginDraggingSession(with: items, event: event, source: self)
        sessionNumber = session.draggingSequenceNumber
        session.animatesToStartingPositionsOnCancelOrFail = false
        session.draggingFormation = .stack
        if tip != origin || pendingEnd {
            Task { [weak self] in
                guard let self, self.offer?.id == offer.id, !self.released else { return }
                if !self.update(at: self.tip, ended: self.pendingEnd) { self.cancel() }
            }
        }
    }
    func update(at point: CGPoint, ended: Bool) -> Bool {
        guard enabled, let offer, !released else { return false }
        tip = point
        pendingEnd = ended
        guard began else { return true }
        if point != posted {
            let drag = InputFrame(.move(delta: point - posted, drag: 0, pressure: 1))
            guard device.post(drag, at: point) else { return false }
            posted = point
        }
        if ended {
            guard device.post(Self.button(false), at: point) else { return false }
            released = true
            armTimeout(10, id: offer.id)
        }
        return true
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .outsideApplication && enabled ? .copy : []
    }
    func ignoreModifierKeys(for session: NSDraggingSession) -> Bool { true }
    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        guard panel != nil, sessionNumber == session.draggingSequenceNumber else { return }
        if !operation.contains(.copy), let offer { discard(offer.id) }
        clear()
    }
    private func armTimeout(_ seconds: Int, id: UUID) {
        timeout?.cancel()
        timeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled, let self, self.offer?.id == id else { return }
            self.cancel()
            self.onError("系统未能完成拖动，请检查文件权限后重试。")
        }
    }
    func cancel() {
        releasedButton()
        guard let offer else { return }
        if !released {
            if began { escape(at: posted) }
            _ = device.post(Self.button(false), at: posted)
        }
        discard(offer.id)
        clear()
    }
    private func clear() {
        timeout?.cancel()
        timeout = nil
        sessionNumber = nil
        panel?.orderOut(nil)
        panel = nil
        offer = nil
        began = false
        pendingEnd = false
        released = false
    }
}
