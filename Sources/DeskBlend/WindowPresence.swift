import AppKit

/// An activatable window on the pointer's display, including another app's full-screen Space.
/// Keep the surface clear while ordered in so AppKit has a real target for activation.
private final class PointerPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    init() {
        let rect = CGRect(x: 0, y: 0, width: 1, height: 1)
        super.init(contentRect: rect, styleMask: [.borderless], backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        isExcludedFromWindowsMenu = true
        animationBehavior = .none
        isOpaque = false
        hasShadow = false
        backgroundColor = .clear
        ignoresMouseEvents = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .canJoinAllApplications, .fullScreenAuxiliary, .transient, .ignoresCycle]
    }

    func present() {
        let point = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(point) } ?? NSScreen.main
        let area = screen?.visibleFrame ?? CGRect(origin: point, size: .zero)
        let target = CGPoint(x: area.midX, y: area.midY)
        if frame.origin != target { setFrameOrigin(target) }
        makeKeyAndOrderFront(nil)
    }
}

/// Only the main and restricted-input windows affect the Dock policy.
@MainActor
final class WindowPresence: NSObject {
    private enum SettingsReturn {
        case onRelease(wasHidden: Bool)
        case onSpaceReturn(wasHidden: Bool)
    }
    private var open = Set<ObjectIdentifier>()
    private weak var main: NSWindow?
    private var pointerPanel: PointerPanel?
    private var activatingPointer = false
    private var settingsReturn: SettingsReturn?
    private var policy: NSApplication.ActivationPolicy?
    private let setPolicy: (NSApplication.ActivationPolicy) -> Bool

    init(setPolicy: @escaping (NSApplication.ActivationPolicy) -> Bool = { NSApp.setActivationPolicy($0) }) {
        self.setPolicy = setPolicy
        super.init()
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(spaceChanged),
            name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
    }

    func willShow(_ window: NSWindow, asMain: Bool = false) {
        if asMain {
            main = window
            settingsReturn = nil // Explicit Dock, menu and reopen actions take precedence.
        }
        if open.insert(ObjectIdentifier(window)).inserted {
            NotificationCenter.default.addObserver(self, selector: #selector(willClose),
                                                    name: NSWindow.willCloseNotification, object: window)
        }
        apply(.regular)
    }

    static func behindMain(active: Bool, hidden: Bool, visible: Bool, minimized: Bool) -> Bool {
        !active && !minimized && (visible || hidden)
    }

    func preparePointerPanel() {
        if pointerPanel == nil { pointerPanel = PointerPanel() }
    }

    func beginPointerActivation(active: Bool = NSApp.isActive, hidden: Bool = NSApp.isHidden,
                                usingPrompt: Bool = false) {
        guard !active, !activatingPointer else { return }
        activatingPointer = true
        // Reordering a window on an inactive Space can make Dock switch to it.
        if case .onSpaceReturn(let wasHidden) = settingsReturn {
            settingsReturn = .onRelease(wasHidden: wasHidden)
        } else if settingsReturn == nil, let main, open.contains(ObjectIdentifier(main)), main.isOnActiveSpace,
                  Self.behindMain(active: active, hidden: hidden, visible: main.isVisible, minimized: main.isMiniaturized) {
            settingsReturn = .onRelease(wasHidden: hidden)
            main.orderOut(nil)
        }
        // The restricted prompt supplies its own key window and first responder.
        guard !usingPrompt else { return }
        preparePointerPanel()
        pointerPanel?.present()
    }

    func endPointerActivation() {
        activatingPointer = false
        if pointerPanel?.isVisible == true { pointerPanel?.orderOut(nil) }
        guard case .onRelease(let hidden) = settingsReturn else { return }
        settingsReturn = .onSpaceReturn(wasHidden: hidden)
        spaceChanged()
    }

    @objc private func spaceChanged() {
        guard case .onSpaceReturn(let hidden) = settingsReturn, let main, main.isOnActiveSpace else { return }
        settingsReturn = nil
        guard open.contains(ObjectIdentifier(main)), !main.isMiniaturized, !main.isVisible else { return }
        main.order(.below, relativeTo: 0)
        if hidden && !NSApp.isHidden { NSApp.hide(nil) }
    }

    @objc private func willClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        if main === window { main = nil; settingsReturn = nil }
        NotificationCenter.default.removeObserver(self, name: NSWindow.willCloseNotification, object: window)
        open.remove(ObjectIdentifier(window))
        guard open.isEmpty else { return }
        // A replacement window may open during the same event.
        Task { @MainActor [weak self] in
            guard let self, open.isEmpty else { return }
            apply(.accessory)
        }
    }

    private func apply(_ requested: NSApplication.ActivationPolicy) {
        guard policy != requested else { return }
        if setPolicy(requested) {
            policy = requested
        } else {
            NSLog("DeskBlend could not set activation policy %ld", requested.rawValue)
        }
    }
}
