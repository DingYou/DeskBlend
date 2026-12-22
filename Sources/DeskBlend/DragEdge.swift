import AppKit

/// Finder may use a per-session pasteboard instead of the named drag board.
/// A narrow native drag destination can see the real board over a live seam.
/// Never accept a local drop, initiate a move, or interact with the clipboard.
@MainActor
final class DragEdge: NSView {
    private(set) var board: NSPasteboard?

    static func target(at point: CGPoint, layout: DisplayLayout, mainHeight: CGFloat) -> CGRect? {
        guard let local = layout.local.first(where: { $0.rect.hasPoint(point) }) else { return nil }
        for segment in layout.segments where segment.edge.local == local.id && !layout.settings.disabled.contains(segment.edge) {
            let side = segment.edge.side
            let distance = side.sign * (segment.boundary - side.axis(point))
            guard distance >= 0, distance <= 64, (segment.low..<segment.high).contains(side.along(point)) else { continue }
            let a = side.point(axis: segment.boundary, along: segment.low)
            let b = side.point(axis: segment.boundary - 5 * side.sign, along: segment.high)
            return CGRect(x: min(a.x, b.x), y: mainHeight - max(a.y, b.y), width: abs(b.x - a.x), height: abs(b.y - a.y))
        }
        return nil
    }

    static func makePanel(frame: CGRect) -> NSPanel {
        let panel = NSPanel(contentRect: frame, styleMask: [.nonactivatingPanel, .borderless],
                            backing: .buffered, defer: false)
        panel.level = .popUpMenu
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.hasShadow = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .transient]
        panel.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.035)
        panel.setFrame(frame, display: true)
        return panel
    }
    static func register(at frame: CGRect) -> NSPanel {
        let panel = makePanel(frame: frame)
        let pad = DragEdge(frame: NSRect(origin: .zero, size: frame.size))
        pad.registerForDraggedTypes([.fileURL])
        panel.contentView = pad
        panel.orderFrontRegardless()
        return panel
    }
    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard sender.draggingSourceOperationMask.contains(.copy) else { return [] }
        board = sender.draggingPasteboard
        return .copy
    }
    override func draggingExited(_ sender: (any NSDraggingInfo)?) { board = nil }
    override func draggingEnded(_ sender: any NSDraggingInfo) { board = nil }
    override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool { false }
}
