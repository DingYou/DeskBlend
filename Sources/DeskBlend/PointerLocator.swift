import AppKit

/// Count alternating strokes, not individual packets. Small corrections in
/// the middle of a stroke must not look like a change of direction.
struct PointerShake {
    private struct Axis {
        // Start at the midpoint. After the first half stroke, require 32
        // points of travel back from the latest extreme for each reversal.
        private static let limit: CGFloat = 16
        var last: TimeInterval?
        var lastEnd: CGFloat = 0
        var offset: CGFloat = 0
        var strokes = 0

        mutating func push(_ delta: CGFloat, at now: TimeInterval) -> Bool {
            guard delta != 0 else { return false }
            if let last, now < last || now - last > 0.16 { self = Self() }
            if last == nil { last = now }
            offset = min(Self.limit, max(-Self.limit, offset + delta))
            guard abs(offset) == Self.limit, offset != lastEnd else { return false }
            lastEnd = offset
            last = now
            strokes = min(4, strokes + 1)
            return strokes == 4
        }
    }

    private var x = Axis()
    private var y = Axis()

    mutating func push(_ delta: CGPoint, at now: TimeInterval) -> Bool {
        let horizontal = x.push(delta.x, at: now)
        let vertical = y.push(delta.y, at: now)
        return horizontal || vertical
    }
}

/// A visual aid only. Never hide, replace or move the system cursor, even
/// briefly: the user may reclaim control or cross back during the animation.
@MainActor
final class PointerLocator {
    private var panel: LocatorPanel?
    private var timer: Timer?
    private var lastFrame: TimeInterval = 0
    private var shrinkAt: TimeInterval = 0
    private var progress: CGFloat = 0

    func show() {
        let now = ProcessInfo.processInfo.systemUptime
        shrinkAt = now + 0.28
        guard timer == nil else { return }
        lastFrame = now
        // Keep AppKit window creation and drawing out of the input delivery path.
        let timer = Timer(timeInterval: 1.0 / 120, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            MainActor.assumeIsolated { self.render() }
        }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func dismiss() {
        guard let timer else { return }
        timer.invalidate()
        self.timer = nil
        progress = 0
        panel?.orderOut(nil)
    }

    private func render() {
        let now = ProcessInfo.processInfo.systemUptime
        if now < shrinkAt {
            progress = min(1, progress + (now - lastFrame) / 0.1)
        } else {
            progress -= (now - max(lastFrame, shrinkAt)) / 0.22
            guard progress > 0 else { dismiss(); return }
        }
        lastFrame = now
        if panel == nil { panel = LocatorPanel() }
        let eased = progress * progress * (3 - 2 * progress)
        panel?.present(at: NSEvent.mouseLocation, progress: eased)
    }
}

@MainActor
final class LocatorPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    private let magnification: CGFloat = 3
    private let pointer = NSImageView()
    private var anchor = CGPoint.zero

    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        isExcludedFromWindowsMenu = true
        animationBehavior = .none
        isOpaque = false
        hasShadow = false
        backgroundColor = .clear
        ignoresMouseEvents = true
        // Draw at the system cursor's window level so the enlarged image
        // covers the native cursor instead of leaving a smaller cursor
        // visible inside it. The panel remains click-through and nonactive.
        level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.cursorWindow)))
        collectionBehavior = [.canJoinAllSpaces, .canJoinAllApplications, .fullScreenAuxiliary, .transient, .ignoresCycle]
        pointer.imageScaling = .scaleProportionallyUpOrDown
        contentView?.addSubview(pointer)
    }

    func prepare(_ cursor: NSCursor) {
        let size = cursor.image.size
        // NSCursor measures its hotspot from the top left. Both the
        // window and the global mouse location use bottom-left origins.
        anchor = CGPoint(x: cursor.hotSpot.x, y: size.height - cursor.hotSpot.y)
        pointer.image = cursor.image
        setContentSize(CGSize(width: size.width * magnification, height: size.height * magnification))
    }

    func present(at point: CGPoint, progress: CGFloat) {
        if !isVisible { prepare(Self.cursor()) }
        guard let size = pointer.image?.size else { return }
        let scale = 1 + (magnification - 1) * progress
        pointer.frame = CGRect(x: anchor.x * (magnification - scale), y: anchor.y * (magnification - scale),
                               width: size.width * scale, height: size.height * scale)
        let origin = CGPoint(x: point.x - anchor.x * magnification, y: point.y - anchor.y * magnification)
        if frame.origin != origin { setFrameOrigin(origin) }
        if !isVisible { orderFrontRegardless() }
    }

    private static func cursor() -> NSCursor {
        // Custom cursors can be empty or as large as a drawing tool's brush.
        guard let cursor = NSCursor.currentSystem, (2...128).contains(cursor.image.size.width),
              (2...128).contains(cursor.image.size.height) else { return .arrow }
        return cursor
    }
}
