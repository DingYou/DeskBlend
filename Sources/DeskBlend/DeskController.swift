import Foundation
import Observation

/// Coordinates display exchange, saved arrangements, and bilateral readiness.
/// Neither a local permission nor a successful pairing alone starts forwarding.
@MainActor @Observable
final class DeskController {
    let session: InputSession
    private(set) var screens: [Monitor]
    private(set) var peerScreens: [Monitor] = []
    private(set) var layout: DisplayLayout?
    private(set) var localReady = false
    private(set) var peerReady = false
    @ObservationIgnored var onLink: (() -> Void)?
    @ObservationIgnored var inputAllowed: () -> Bool = { true }
    private let links: Connections
    private let defaults: UserDefaults
    @ObservationIgnored private var lastAnnouncement: TimeInterval = 0
    @ObservationIgnored private var readySince: TimeInterval = 0

    init(links: Connections, device: any InputDevice, screens: [Monitor], defaults: UserDefaults = .standard) {
        self.links = links
        self.defaults = defaults
        self.screens = screens
        session = InputSession(device: device)
        session.send = { [weak links, weak session] in links?.publish(.input($0), captured: session?.capturedAt) }
        session.onPosted = { [weak links] in links?.inputPosted() }
        links.onConnectionChanged = { [weak self] connected in self?.changed(connected) }
        links.onInput = { [weak self] in
            guard let self else { return }
            guard self.inputAllowed() else { self.setReady(false); return }
            let receipt = self.links.inputReceipt
            self.session.receive($0, now: self.now, arrived: receipt?.arrived, originalMoves: receipt?.originalMoves ?? [])
        }
        links.onSite = { [weak self] in self?.updateRemote($0, ready: $1) }
        links.onLayout = { [weak self] in self?.accept($0) }
    }
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
    private var archive: LayoutArchive? {
        guard let local = links.localPin, let peer = links.online?.pin else { return nil }
        return .init(defaults: defaults, localPin: local, peerPin: peer)
    }
    private func changed(_ connected: Bool) {
        invalidatePeerDesktop(reason: .disconnected)
        onLink?()
        if connected { announce() }
    }
    func invalidatePeerDesktop(reason: ControlEnd = .unavailable) {
        peerReady = false
        peerScreens = []
        layout = nil
        configure(reason: reason)
    }
    private func announce() {
        guard links.online != nil, Monitor.validGroup(screens) else { return }
        links.publish(.site(screens, ready: localReady))
        lastAnnouncement = now
    }
    func tick(now: TimeInterval) {
        session.tick(now: now)
        if links.online != nil && peerScreens.isEmpty && now - lastAnnouncement >= 1 { announce() }
    }

    private func updateRemote(_ monitors: [Monitor], ready: Bool) {
        guard let archive, Monitor.validGroup(monitors) else { return }
        // Keep the same routing snapshot for label-only changes and reordering.
        // Rebuilding it would make InputSession release a held drag or key.
        let changed = !Monitor.sameLayout(monitors, as: peerScreens)
        let becameReady = ready && !peerReady
        if changed { peerScreens = monitors }
        peerReady = ready
        if changed, Monitor.validGroup(screens) { layout = archive.load(local: screens, remote: monitors) }
        // An unlocking peer has forgotten our screens even if its own screens
        // haven't changed. Reply once on the rising edge, never on every echo.
        if changed || becameReady {
            announce()
            if let update = archive.saved(local: screens, remote: peerScreens) { links.publish(.layout(update)) }
        }
        configure(reason: changed ? .layout : .unavailable)
    }
    func updateScreens(_ monitors: [Monitor]) {
        guard monitors != screens, !Monitor.sameLayout(monitors, as: screens) else { return }
        session.stop(now: now, reason: .layout)
        if !Monitor.validGroup(monitors) {
            // Withdraw readiness with the last valid site. An empty site is
            // invalid on the wire, but losing a display does not lose trust.
            setReady(false)
            screens = []
            layout = nil
        } else {
            screens = monitors
            if !peerScreens.isEmpty { layout = archive?.load(local: monitors, remote: peerScreens) }
            announce()
            if let update = archive?.saved(local: screens, remote: peerScreens) { links.publish(.layout(update)) }
        }
        configure()
    }
    func save(_ newLayout: DisplayLayout) {
        guard newLayout.local == screens, newLayout.remote == peerScreens, let update = archive?.save(newLayout) else { return }
        layout = newLayout
        configure()
        links.publish(.layout(update))
    }
    private func accept(_ update: LayoutUpdate) {
        guard let archive, let layout = archive.store(update, local: screens, remote: peerScreens) else { return }
        self.layout = layout
        configure()
    }
    func setReady(_ ready: Bool) {
        let value = ready && Monitor.validGroup(screens)
        guard value != localReady else { return }
        localReady = value
        if value { readySince = now }
        // The peer must see readiness before our new keyboard session ID.
        if value { announce() }
        configure(reason: .unavailable)
        if !value { announce() }
    }
    private func configure(reason: ControlEnd = .layout) {
        let time = now
        session.configure(layout: layout, enabled: localReady && peerReady && links.online != nil, now: time,
                          readyDuration: time - readySince, reason: reason)
    }
}
