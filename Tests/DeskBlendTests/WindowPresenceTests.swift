import AppKit
import Testing
@testable import DeskBlend

/// Keep the AppKit window and ordering real. Only the desktop assignment is simulated.
private final class SettingsWindow: NSWindow {
    var currentSpace = true
    override var isOnActiveSpace: Bool { currentSpace }
}

@Suite @MainActor struct WindowPresenceTests {
    @Test func activationPanelIsReusedAndRepositionedAfterRelease() throws {
        let presence = WindowPresence { _ in true }
        _ = NSApplication.shared
        defer { presence.endPointerActivation() }
        let before = NSApp.windows
        presence.preparePointerPanel()
        presence.preparePointerPanel()
        let prepared = NSApp.windows.filter { !before.contains($0) && $0 is NSPanel }
        #expect(prepared.count == 1 && prepared.first?.isVisible == false)
        presence.beginPointerActivation(active: false, hidden: false)
        let panel = try #require(NSApp.windows.first { !before.contains($0) && $0 is NSPanel && $0.isVisible })
        #expect(panel === prepared.first)
        let expected = panel.frame
        presence.endPointerActivation()
        #expect(!panel.isVisible)
        panel.setFrameOrigin(.init(x: expected.minX + 50, y: expected.minY + 50))
        presence.beginPointerActivation(active: false, hidden: false)
        #expect(panel.isVisible && panel.frame == expected)
    }

    @Test func settingsOnAnotherSpaceStayOrderedThereDuringHandoff() {
        let presence = WindowPresence { _ in true }
        let main = window()
        defer { main.close() }
        presence.willShow(main, asMain: true)
        main.orderFront(nil)
        main.currentSpace = false
        let frame = main.frame
        presence.beginPointerActivation(active: false, hidden: false)
        #expect(main.isVisible)
        presence.endPointerActivation()
        #expect(main.isVisible && main.frame == frame)
    }

    @Test(arguments: [true, false])
    func movingAwayWhileWaitingDoesNotRestoreSettingsUntilTheirSpaceIsActive(close: Bool) {
        let presence = WindowPresence { _ in true }
        let main = window()
        defer { main.close() }
        presence.willShow(main, asMain: true)
        main.orderFront(nil)
        presence.beginPointerActivation(active: false, hidden: false)
        main.currentSpace = false
        presence.endPointerActivation()
        presence.endPointerActivation()
        #expect(!main.isVisible)
        if close { main.close() }
        main.currentSpace = true
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        #expect(main.isVisible != close)
    }

    @Test func restrictedPromptNeedsNoAdditionalKeyWindow() {
        let presence = WindowPresence { _ in true }
        let main = window()
        defer { presence.endPointerActivation(); main.close() }
        presence.willShow(main, asMain: true)
        main.orderFront(nil)
        let before = NSApp.windows
        presence.beginPointerActivation(active: false, hidden: false, usingPrompt: true)
        #expect(!main.isVisible)
        #expect(!NSApp.windows.contains { !before.contains($0) && $0 is NSPanel && $0.isVisible })
    }

    @Test func alreadyActiveAppKeepsItsKeyWindow() {
        let presence = WindowPresence { _ in true }
        let main = window()
        defer { presence.endPointerActivation(); main.close() }
        presence.willShow(main, asMain: true)
        main.orderFront(nil)
        let before = NSApp.windows
        presence.beginPointerActivation(active: true, hidden: false)
        #expect(main.isVisible)
        #expect(!NSApp.windows.contains { !before.contains($0) && $0 is NSPanel && $0.isVisible })
    }

    @Test(arguments: [true, false])
    func handoffHasAnInvisibleActivationTargetWithoutShowingSettings(open: Bool) throws {
        let presence = WindowPresence { _ in true }
        let main = window()
        defer { presence.endPointerActivation(); main.close() }
        if open {
            presence.willShow(main, asMain: true)
            main.orderFront(nil)
        }
        let before = NSApp.windows
        presence.beginPointerActivation(active: false, hidden: false)
        let panels = NSApp.windows.compactMap { $0 as? NSPanel }.filter { !before.contains($0) && $0.isVisible }
        let target = try #require(panels.first)
        #expect(panels.count == 1)
        #expect(!main.isVisible)
        #expect(target.canBecomeKey && !target.canBecomeMain)
        #expect(!target.styleMask.contains(.nonactivatingPanel))
        #expect(target.ignoresMouseEvents && !target.isOpaque && !target.hasShadow)
        #expect(target.backgroundColor.alphaComponent == 0)
        #expect(target.collectionBehavior.contains([.canJoinAllSpaces, .canJoinAllApplications, .fullScreenAuxiliary]))
        #expect(target.collectionBehavior.contains([.transient, .ignoresCycle]))
        #expect(target.isExcludedFromWindowsMenu)
        presence.beginPointerActivation(active: false, hidden: false)
        #expect(target.isVisible)
        presence.endPointerActivation()
        #expect(!target.isVisible && main.isVisible == open)
        #expect(!NSApp.windows.contains { !before.contains($0) && $0 is NSPanel && $0.isVisible })
    }

    @Test func activatingForPointerLeavesSettingsBehindAndKeepsItsContents() {
        let presence = WindowPresence { _ in true }
        let main = window(), strip = window()
        defer { strip.close(); main.close() }
        let content = main.contentView
        presence.willShow(main, asMain: true)
        main.orderFront(nil)
        let frame = main.frame
        #expect(main.isVisible)
        presence.beginPointerActivation(active: false, hidden: false)
        #expect(!main.isVisible)
        presence.willShow(strip)
        strip.orderFront(nil)
        #expect(!main.isVisible && strip.isVisible)
        presence.endPointerActivation()
        #expect(main.isVisible && main.frame == frame && main.contentView === content)
        #expect(main.orderedIndex > strip.orderedIndex)
        presence.beginPointerActivation(active: true, hidden: false)
        #expect(main.isVisible)
        presence.endPointerActivation()
    }

    @Test func explicitReopenAndClosedWindowWinOverTemporaryActivation() {
        let presence = WindowPresence { _ in true }
        let main = window()
        defer { main.close() }
        presence.willShow(main, asMain: true)
        main.orderFront(nil)
        presence.beginPointerActivation(active: false, hidden: false)
        presence.willShow(main, asMain: true)
        main.orderFront(nil)
        presence.endPointerActivation()
        #expect(main.isVisible)
        main.close()
        presence.beginPointerActivation(active: false, hidden: false)
        presence.endPointerActivation()
        #expect(!main.isVisible)
    }

    @Test func temporaryActivationDoesNotShowInactiveWindows() {
        #expect(WindowPresence.behindMain(active: false, hidden: false, visible: true, minimized: false))
        #expect(!WindowPresence.behindMain(active: true, hidden: false, visible: true, minimized: false))
        #expect(!WindowPresence.behindMain(active: false, hidden: false, visible: false, minimized: false))
        #expect(!WindowPresence.behindMain(active: false, hidden: false, visible: true, minimized: true))
        #expect(WindowPresence.behindMain(active: false, hidden: true, visible: false, minimized: false))
    }

    private func window() -> SettingsWindow {
        _ = NSApplication.shared
        let window = SettingsWindow(contentRect: .init(x: 0, y: 0, width: 300, height: 200),
                              styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        return window
    }

    @Test func repeatedShowAndReuseAfterClose() async throws {
        var policies: [NSApplication.ActivationPolicy] = []
        let presence = WindowPresence { policies.append($0); return true }
        let main = window()
        presence.willShow(main)
        presence.willShow(main)
        #expect(policies == [.regular])
        main.close()
        try await eventually { policies.last == .accessory }
        presence.willShow(main)
        // AppKit emits a second willClose only after the window has been ordered in again.
        main.orderFront(nil)
        main.close()
        try await eventually { policies.last == .accessory }
        #expect(policies == [.regular, .accessory, .regular, .accessory])
    }

    @Test(arguments: [true, false])
    func onlyTheLastTrackedWindowCounts(mainFirst: Bool) async throws {
        var policies: [NSApplication.ActivationPolicy] = []
        let presence = WindowPresence { policies.append($0); return true }
        let main = window(), login = window()
        presence.preparePointerPanel()
        presence.willShow(main)
        presence.willShow(login)
        (mainFirst ? main : login).close()
        await Task.yield()
        #expect(policies == [.regular])
        (mainFirst ? login : main).close()
        try await eventually { policies.last == .accessory }
        #expect(policies == [.regular, .accessory])
    }

    @Test func replacingOrReopeningDuringCloseDoesNotHideTheApplication() async throws {
        var policies: [NSApplication.ActivationPolicy] = []
        let presence = WindowPresence { policies.append($0); return true }
        let first = window(), second = window()
        presence.willShow(first)
        first.close()
        presence.willShow(second)
        second.close()
        presence.willShow(second)
        second.orderFront(nil)
        await Task.yield()
        #expect(policies == [.regular])
        second.close()
        try await eventually { policies.last == .accessory }
        #expect(policies == [.regular, .accessory])
    }

    @Test func losingFocusOrVisibilityIsNotClosing() async throws {
        var policies: [NSApplication.ActivationPolicy] = []
        let presence = WindowPresence { policies.append($0); return true }
        let main = window()
        presence.willShow(main)
        main.orderFront(nil)
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: main)
        NotificationCenter.default.post(name: NSWindow.didMiniaturizeNotification, object: main)
        main.orderOut(nil)
        await Task.yield()
        #expect(policies == [.regular])
        main.close()
        try await eventually { policies.last == .accessory }
    }

    @Test func failedSwitchCanBeRetried() async throws {
        var policies: [NSApplication.ActivationPolicy] = []
        let presence = WindowPresence { policies.append($0); return policies.count > 1 }
        let main = window()
        presence.willShow(main)
        presence.willShow(main)
        #expect(policies == [.regular, .regular])
        main.close()
        try await eventually { policies.last == .accessory }
    }
}
