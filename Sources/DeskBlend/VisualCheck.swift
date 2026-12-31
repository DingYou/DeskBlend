#if DEBUG
import AppKit
import CryptoKit
import LoginKit
import PersonalSetupKit
import SwiftUI
import Synchronization

/// Render shared-input states without installing an event tap.
@MainActor private final class PreviewTap: EventTap {
    private var current: Mode?
    override var mode: Mode? { current }
    override var isEnabled: Bool { current != nil }
    override func start(_ requested: Mode) -> Bool { current = requested; return true }
    override func stop() { current = nil }
}

@MainActor private final class PreviewAudio: AudioHardware {
    var report: (@MainActor @Sendable (AudioReport) -> Void)?
    let laptop: Bool
    init(laptop: Bool) { self.laptop = laptop }
    func configure(_ work: AudioWork) {
        let devices = AudioSide.allCases.map { side in
            LocalAudioDevice(uid: laptop ? "laptop" : "headset", name: laptop ? "MacBook Pro" : "AirPods Pro",
                             kind: laptop ? .builtIn : .bluetooth, side: side)
        }
        let value = AudioReport(scanned: work.scan, devices: devices, playing: work.playback?.stream.id,
                                capturing: work.system?.id, recording: work.microphone != nil,
                                published: work.publishMicrophone, reading: laptop && work.publishMicrophone)
        Task { [weak self] in self?.report?(value) }
    }
    func retry() {}
    func terminate() {}
}

private final class PreviewSensor: AmbientDevice {
    func read() -> AmbientLight? { .init(lux: 320, cct: 3840) }
}

private final class VolatilePair: PeerStore {
    var peer: TrustedPeer?
    var pendingRemoval = false
    var pendingLoginCleanup = false
    func read() throws -> TrustedPeer? { peer }
    func save(_ peer: TrustedPeer?) throws { self.peer = peer }
}

private final class PreviewLoginStore: LoginRecordStore, @unchecked Sendable {
    private var material: LoginMaterial?
    func read() throws -> LoginMaterial? { material }
    func write(_ value: LoginMaterial?) throws { material = value }
}

/// Development-only render pass. No Bonjour, real credentials or event taps.
/// The connected and comparison pages use two isolated local TLS endpoints.
@MainActor
enum VisualCheck {
    static func render(to directory: URL) async {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let key = "local.deskblend.ui.\(UUID().uuidString)"
            guard let isolated = UserDefaults(suiteName: key) else { throw CocoaError(.fileWriteUnknown) }
            defer { isolated.removePersistentDomain(forName: key) }
            let local = Connections(name: "我的 MacBook", vault: VolatilePair(), localTest: true)
            let other = Connections(name: "工作 Mac", vault: VolatilePair(), localTest: true)
            let board = NSPasteboard.withUniqueName(), peerBoard = NSPasteboard.withUniqueName()
            var grants = Permissions(listen: false, post: false, targets: true, secure: false)
            // The renderer must never sample hardware or change real gamma.
            let simulateConflict = Mutex(false)
            func panels() -> [ColorScreen] {
                [0, 90].map { angle in
                    let hdr = angle == 90 && simulateConflict.withLock({ $0 })
                    return ColorScreen(id: "demo-\(angle)", displayID: UInt32(angle + 1),
                                       hardware: .init(vendor: 0x10ac, product: 1, serial: UInt32(angle + 1)),
                                       name: hdr ? "HDR Display" : "Dell P2422HE", rotation: angle, extendedRange: hdr)
                }
            }
            func colors(_ links: Connections) -> ColorSyncController {
                let ramps = Mutex([String: GammaRamp]())
                let access = GammaAccess(read: { screen in
                    if screen.rotation == 0 && simulateConflict.withLock({ $0 }) {
                        return GammaRamp(red: [0, 1], green: [0, 0.85], blue: [0, 0.6])
                    }
                    return ramps.withLock { $0[screen.id] } ?? GammaRamp(red: [0, 1], green: [0, 1], blue: [0, 1])
                }, write: { screen, table in
                    ramps.withLock { $0[screen.id] = table }
                    return true
                }, profiles: { [] })
                let sampler = AmbientSampler(lidClosed: { false }, open: { PreviewSensor() })
                return ColorSyncController(links: links, defaults: isolated, sampler: sampler, access: access, screens: panels)
            }
            let peerColors = colors(other)
            let ignoreWrites = Mutex(false)
            let lights = BrightnessAccess { screen, _ in
                guard !simulateConflict.withLock({ $0 }) else { return .failure(.identity) }
                let value = Mutex(50)
                return .success(BrightnessPort(path: UInt64(screen.displayID), read: {
                    .success(Backlight(current: value.withLock { $0 }, maximum: 100))
                }, write: { level, _ in
                    if ignoreWrites.withLock({ $0 }) { return screen.vertical ? .failed(-1) : .sent }
                    value.withLock { $0 = level }
                    return .sent
                }))
            }
            let brightness = BrightnessSyncController(links: local, defaults: isolated, source: .init { 222 },
                                                      access: lights, screens: panels)
            let peerBrightness = BrightnessSyncController(links: other, defaults: isolated, source: .init { 222 },
                                                          access: lights, screens: { [] })
            let tap = PreviewTap(marker: 0)
            let model = AppModel(defaults: isolated, connections: local, board: board, eventTap: tap,
                                 readPermissions: { grants }, secureInput: { grants.secure }, colorSync: colors(local),
                                 brightnessSync: brightness, audioHardware: PreviewAudio(laptop: true))
            let peerAudio = AudioSharing(links: other, defaults: isolated, hardware: PreviewAudio(laptop: false))
            defer { peerAudio.terminate() }
            model.checkFreshPermissions = { nil }
            let peerSharing = Sharing(links: other, board: peerBoard)
            let peerAccess = AccessCenter(links: other)
            model.access.console = { .desktop }
            model.access.login.inspect = { .personalInstallation(PersonalPlanPreview.make(.install)) }
            model.access.login.executeSetup = { _, _ in throw SetupError.cancelled }
            peerAccess.console = { .desktop }
            peerAccess.canPost = { true }
            peerAccess.receiver.beginMonitoring = { true }
            peerAccess.receiver.localActivity = { false }
            var receivedTabs = 0
            peerAccess.receiver.post = { action in
                guard action == .key(48, 0) else { return false }
                receivedTabs += 1
                return true
            }
            model.launch()
            defer { model.terminate(); other.stop() }
            let win = NSWindow(contentRect: .init(x: 0, y: 0, width: 910, height: 705),
                               styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
            win.titlebarAppearsTransparent = true
            let view = NSHostingView(rootView: RootView(model: model))
            win.contentView = view
            win.setContentSize(.init(width: 910, height: 705))
            func capture(_ name: String, delay: Int = 220) async throws {
                try await Task.sleep(for: .milliseconds(delay))
                guard let view = win.contentView else { throw CocoaError(.fileWriteUnknown) }
                view.layoutSubtreeIfNeeded()
                win.displayIfNeeded()
                guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(view.bounds.width),
                                                 pixelsHigh: Int(view.bounds.height), bitsPerSample: 8, samplesPerPixel: 4,
                                                 hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                                 bytesPerRow: 0, bitsPerPixel: 0) else { throw CocoaError(.fileWriteUnknown) }
                view.cacheDisplay(in: view.bounds, to: rep)
                guard let data = rep.representation(using: .png, properties: [:]) else { throw CocoaError(.fileWriteUnknown) }
                try data.write(to: directory.appendingPathComponent(name + ".png"))
            }
            func waitFor(_ ready: () -> Bool) async throws {
                let start = ContinuousClock.now
                while !ready() {
                    if ContinuousClock.now - start > .seconds(6) { throw WireError.timeout }
                    try await Task.sleep(for: .milliseconds(20))
                }
            }
            for dark in [false, true] {
                win.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                for (idx, page) in Page.allCases.enumerated() {
                    model.page = page
                    try await capture("\(dark ? "dark" : "page")-\(idx)")
                }
            }
            win.setContentSize(.init(width: 838, height: 622))
            model.page = .input
            model.quitOnCommandQ = true
            model.lockAllMacs = true
            model.reverseVerticalScroll = true
            try await capture("shortcuts-small")
            model.quitOnCommandQ = false
            model.lockAllMacs = false
            model.reverseVerticalScroll = false
            model.page = .permissions
            try await capture("permissions-pending-small")
            model.checkFreshPermissions = { Permissions(listen: true, post: true, targets: true, secure: false) }
            model.reviewPermissions()
            try await waitFor { model.permissionState(\.listen) == .needsReopen }
            try await capture("permissions-reopen-small")
            grants.listen = true
            grants.post = true
            model.refreshPermissions()
            win.appearance = NSAppearance(named: .aqua)
            try await capture("permissions-ready-small")
            win.setContentSize(.init(width: 910, height: 705))
            model.page = .connection
            local.start(try DeviceIdentity(key: P256.Signing.PrivateKey()), mode: .auto)
            other.start(try DeviceIdentity(key: P256.Signing.PrivateKey()), mode: .auto)
            try await waitFor { local.port != nil && other.port != nil }
            guard let port = other.port else { throw WireError.timeout }
            local.connectTest(port: port)
            try await waitFor { !local.available.isEmpty && !other.available.isEmpty }
            try await capture("discovered")
            guard let pin = other.localPin else { throw WireError.invalidPeer }
            model.pair(pin)
            try await waitFor { local.confirmation?.code != nil && other.confirmation?.code != nil }
            guard local.confirmation?.code == other.confirmation?.code else { throw WireError.invalidPeer }
            try await capture("pairing")
            local.approve()
            other.approve()
            try await waitFor { local.online != nil && other.online != nil }
            other.publish(.site([Monitor("test", 0, 0, 1440, 900)], ready: false))
            try await waitFor { model.desk.layout != nil && local.latency.samples.count >= 3 }
            if var layout = model.desk.layout {
                layout.move(near: CGPoint(x: 1512, y: 441))
                model.desk.save(layout)
                model.page = .layout
                try await capture("layout-synced")
                model.page = .connection
            }
            if CommandLine.arguments.contains("--full-history") {
                try await Task.sleep(for: .seconds(60))
                guard local.latency.samples.count >= 50, local.online != nil else { throw WireError.timeout }
            }
            try await capture("connected")
            model.page = .permissions
            win.setContentSize(.init(width: 838, height: 1460))
            try await capture("timings")
            win.setContentSize(.init(width: 910, height: 705))
            model.page = .connection
            model.setSharing(true)
            tap.interrupted(.timeout)
            try await capture("input-retrying")
            try await waitFor { model.desk.localReady }
            model.page = .permissions
            try await capture("input-recovered")
            model.page = .input
            grants.secure = true
            model.refreshPermissions()
            try await capture("input-paused")
            grants.secure = false
            try await waitFor { model.desk.localReady }
            model.setSharing(false)
            model.page = .colorSync
            model.colorSync.set(.init(enabled: true, role: .source))
            brightness.set(.init(enabled: true, role: .source, offsets: ["demo-90": 20]))
            try await waitFor { model.colorSync.hasSensor }
            try await capture("color-waiting")
            peerColors.set(.init(enabled: true, role: .receiver))
            peerBrightness.set(.init(enabled: true, role: .receiver))
            try await waitFor {
                model.colorSync.direction == .source && peerColors.sample?.light != nil &&
                    brightness.panels.compactMap(\.current) == [89, 97] && peerBrightness.nits == 222
            }
            try await capture("color-source")
            model.colorSync.set(.init(enabled: true, role: .receiver, strength: 80, offset: -100,
                                      offsets: ["demo-0": -150, "demo-90": 100]))
            peerColors.set(.init(enabled: true, role: .source))
            brightness.set(.init(enabled: true, role: .receiver, offsets: ["demo-90": -5]))
            peerBrightness.set(.init(enabled: true, role: .source))
            try await waitFor {
                peerColors.tick()
                peerBrightness.tick()
                return model.colorSync.direction == .receiver && model.colorSync.panels.count == 2 &&
                    brightness.panels.compactMap(\.current) == [89, 87] &&
                    model.colorSync.panels.allSatisfy { $0.kelvin != nil && $0.issue == nil }
            }
            try await capture("color-follow", delay: 1200)
            win.setContentSize(.init(width: 838, height: 622))
            win.appearance = NSAppearance(named: .darkAqua)
            try await capture("color-follow-small")
            brightness.set(.init(enabled: true, role: .receiver, curves: [
                "demo-0": .init(low: 34, middle: 122, high: 205),
                "demo-90": .init(high: 280)
            ]))
            try await waitFor { brightness.panels.compactMap(\.current) == [100, 79] }
            try await capture("brightness-limited-small")
            ignoreWrites.withLock { $0 = true }
            brightness.set(.init(enabled: true, role: .receiver))
            try await waitFor { brightness.panels.map(\.issue) == [.unchanged, .writeFailed] }
            try await capture("brightness-write-small")
            ignoreWrites.withLock { $0 = false }
            simulateConflict.withLock { $0 = true }
            model.colorSync.displaysChanged()
            // Begin a fresh detection scenario after the simulated write failures.
            brightness.displaysChanged(retry: true)
            try await waitFor {
                model.colorSync.panels.map(\.issue) == [.conflict, .extendedRange] &&
                    brightness.panels.map(\.issue) == [.identity, .extended]
            }
            try await capture("color-warnings-small")
            win.appearance = NSAppearance(named: .aqua)
            let calibration = NSHostingView(rootView: BrightnessCalibration(screen: panels()[0],
                saved: .init(low: 34, middle: 122, high: 205), save: { _ in }))
            win.contentView = calibration
            win.setContentSize(calibration.fittingSize)
            try await capture("brightness-calibration")
            win.contentView = view
            win.setContentSize(.init(width: 910, height: 705))
            model.colorSync.disable()
            peerColors.terminate()
            brightness.disable()
            peerBrightness.terminate()
            model.page = .access
            guard peerAccess.setLockGrant(true) else { throw WireError.protocolViolation }
            peerAccess.console = { .locked }
            peerAccess.setConsole(.locked)
            try await waitFor { model.access.control.offer?.surface == .locked }
            try await capture("access")
            local.updateAccess {
                $0.bootContact = BootContact(host: .init("192.0.2.18"), route: .init(kind: .wifi, name: "en0"), peer: pin)
            }
            for tab in AccessTab.allCases {
                model.accessTab = tab
                win.setContentSize(.init(width: 838, height: 622))
                win.appearance = NSAppearance(named: .darkAqua)
                try await capture("access-small-\(tab)")
                win.setContentSize(.init(width: 910, height: 705))
                win.appearance = NSAppearance(named: .aqua)
                try await capture("access-\(tab)")
            }
            model.accessTab = .service
            model.setSharing(true)
            model.startProbe(intercept: false)
            await model.access.login.refresh()
            guard model.sharing, model.probe.isActive, model.access.login.canManage() else { throw WireError.protocolViolation }
            try await capture("personal-during-sharing")
            model.stopProbe()
            model.setSharing(false)
            for (state, name) in [(LoginManagement.Installation.upgrade, "upgrade"), (.repair, "repair"),
                                  (.misplaced, "misplaced")] {
                model.access.login.inspect = {
                    if state == .misplaced { return .init(personal: true, state: state) }
                    return .personalInstallation(PersonalPlanPreview.make(state == .upgrade ? .upgrade : .repair))
                }
                await model.access.login.refresh()
                try await capture("personal-\(name)")
                win.setContentSize(.init(width: 838, height: 622))
                win.appearance = NSAppearance(named: .darkAqua)
                try await capture("personal-\(name)-small")
                win.setContentSize(.init(width: 910, height: 705))
                win.appearance = NSAppearance(named: .aqua)
            }
            model.access.login.inspect = { .personalInstallation(PersonalPlanPreview.make()) }
            let broker = LoginAuthority(store: PreviewLoginStore())
            model.access.login.operation = { broker.handle($0, from: .manager(uid: 501)) }
            await model.access.login.refresh()
            try await capture("personal-service")
            win.setContentSize(.init(width: 838, height: 622))
            win.appearance = NSAppearance(named: .darkAqua)
            model.access.login.inspect = { .personalInstallation(PersonalPlanPreview.make(), agentPending: true) }
            await model.access.login.refresh()
            try await capture("personal-approval-small")
            model.access.login.inspect = { .personalInstallation(PersonalPlanPreview.make()) }
            await model.access.login.refresh()
            await model.access.login.enable()
            guard let id = model.access.login.profile?.id,
                  broker.handle(.heartbeat(id, .postDenied), from: .loginAgent) == .valid else {
                throw WireError.protocolViolation
            }
            await model.access.login.refresh()
            try await capture("personal-diagnostic-small")
            model.access.login.operation = {
                if case .diagnosis = $0 { return .unavailable }
                return broker.handle($0, from: .manager(uid: 501))
            }
            await model.access.login.refresh()
            try await capture("personal-diagnostic-failed-small")
            win.setContentSize(.init(width: 910, height: 705))
            win.appearance = NSAppearance(named: .aqua)
            try await capture("personal-diagnostic-failed")
            model.access.login.operation = { _ in .unavailable }
            await model.access.login.revoke()
            model.page = .connection
            try await capture("pending-login-grant")
            model.access.login.operation = { broker.handle($0, from: .manager(uid: 501)) }
            await model.access.login.revoke()
            model.access.login.inspect = { .personalInstallation(PersonalPlanPreview.make(.install)) }
            await model.access.login.refresh()
            model.accessTab = .screen
            model.page = .connection
            peerAccess.console = { .desktop }
            peerAccess.setConsole(.desktop)
            try await waitFor { model.access.control.offer == nil }
            win.setContentSize(.init(width: 838, height: 622))
            win.appearance = NSAppearance(named: .darkAqua)
            try await capture("connected-small")
            model.page = .audio
            for audio in [model.audio, peerAudio] {
                audio.setEnabled(.output, true)
                audio.setEnabled(.input, true)
                audio.allowLocalMicrophone(true)
            }
            try await waitFor { model.audio.output.connected && model.audio.input.connected }
            try await capture("audio-small-dark")
            win.appearance = NSAppearance(named: .aqua)
            win.setContentSize(.init(width: 910, height: 705))
            for side in AudioSide.allCases {
                let choices = model.audio.devices(side)
                model.audio.select(side, primary: choices.first { $0.kind == .bluetooth },
                                   backup: choices.first { $0.kind == .builtIn })
            }
            try await capture("audio-active")
            model.audio.select(.output, primary: model.audio.devices(.output).first { $0.kind == .builtIn },
                               backup: nil)
            model.audio.setMuted(true)
            win.setContentSize(.init(width: 838, height: 622))
            try await capture("audio-receiving")
            model.audio.disable()
            peerAudio.disable()
            win.appearance = NSAppearance(named: .aqua)
            win.appearance = NSAppearance(named: .darkAqua)
            model.page = .exchange
            model.setExchange(.init(clipboard: true, files: true))
            peerSharing.set(.init(clipboard: true, files: true))
            try await waitFor { model.exchange.link.ready && peerSharing.link.ready }
            try await capture("exchange-small")
            win.setContentSize(.init(width: 910, height: 705))
            win.appearance = NSAppearance(named: .aqua)
            let temporary = directory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: false)
            let source = temporary.appendingPathComponent("设计资料.zip")
            guard FileManager.default.createFile(atPath: source.path, contents: nil) else { throw TransferError.disk }
            let file = try FileHandle(forWritingTo: source)
            try file.truncate(atOffset: 256 * 1024 * 1024)
            try file.close()
            guard let selection = SelectedFiles([source]), let offer = peerSharing.files.publish(selection) else {
                throw TransferError.inaccessible
            }
            let download = Task { try await model.exchange.files.fetch(offer, index: 0, destination: source) }
            try await waitFor { (model.exchange.files.active.first?.received ?? 0) > 0 }
            try await capture("exchange-active", delay: 180)
            _ = try await download.value
            try FileManager.default.removeItem(at: temporary)
            try await capture("exchange-complete")
            model.setExchange(.off)
            peerSharing.set(.off)
            board.releaseGlobally()
            peerBoard.releaseGlobally()
            if let peer = local.trusted {
                peerAccess.console = { .locked }
                peerAccess.setConsole(.locked)
                try await waitFor { model.access.control.offer?.surface == .locked }
                let surface = LoginPad(frame: .zero)
                surface.access = model.access
                let loginPad = NSHostingView(rootView: LoginControllerView(access: model.access, target: peer,
                    pad: surface, start: {}, close: {}))
                win.contentView = loginPad
                win.setContentSize(loginPad.fittingSize)
                try await capture("access-pad")
                guard surface.bounds.width > 400, surface.bounds.height > 100, win.makeFirstResponder(surface) else {
                    throw WireError.invalidSize
                }
                model.access.inForeground = { [weak win, weak surface] in win?.firstResponder === surface }
                model.access.control.begin(now: model.now)
                try await waitFor { model.access.control.active }
                guard let tab = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                    timestamp: model.now, windowNumber: win.windowNumber, context: nil, characters: "",
                    charactersIgnoringModifiers: "", isARepeat: false, keyCode: 48) else { throw WireError.invalidPeer }
                for _ in 0..<20 {
                    surface.keyDown(with: tab)
                    try await Task.sleep(for: .milliseconds(55))
                }
                try await waitFor { receivedTabs == 20 && model.access.control.roundTripMS != nil }
                try await capture("access-pad-active")
                peerAccess.receiver.localActivity = { true }
                peerAccess.tick()
                try await waitFor { !model.access.control.engaged && model.access.control.stopReason == .localActivity }
                try await capture("access-pad-stopped")
                let edgePad = LoginPad(frame: .zero)
                let prompt = EdgePrompt()
                prompt.message = EdgePrompt.readyMessage
                win.contentView = NSHostingView(rootView: LockEdgeBanner(peer: peer.name, prompt: prompt, pad: edgePad))
                win.setContentSize(.init(width: 380, height: 68))
                try await capture("access-edge")
                guard edgePad.bounds.size == CGSize(width: 380, height: 68),
                      win.makeFirstResponder(edgePad) else { throw WireError.invalidSize }
                win.appearance = NSAppearance(named: .darkAqua)
                try await capture("access-edge-dark")
                win.appearance = NSAppearance(named: .aqua)
                peerAccess.console = { .desktop }
                peerAccess.setConsole(.desktop)
            }
            win.contentView = view
            win.setContentSize(.init(width: 838, height: 622))
            model.page = .connection
            local.disconnectCurrent()
            try await waitFor { local.online == nil && other.online == nil }
            try await capture("waiting-small")
            model.stopDiscovery()
            try await capture("stopped-small")
            let pad = NSHostingView(rootView: WindowProbePanel(check: model.windowProbe))
            win.contentView = pad
            win.setContentSize(pad.fittingSize)
            try await capture("window-probe")
            func findPad(_ parent: NSView) -> GesturePad? {
                if let surface = parent as? GesturePad { return surface }
                for item in parent.subviews {
                    if let surface = findPad(item) { return surface }
                }
                return nil
            }
            guard let surface = findPad(pad), surface.bounds.width > 400, surface.bounds.height > 145 else {
                throw CocoaError(.validationMissingMandatoryProperty)
            }
            print("Rendered both appearances, discovery, pairing and connected states · real TLS loopback only")
            model.terminate()
            other.stop()
            isolated.removePersistentDomain(forName: key)
            exit(EXIT_SUCCESS)
        } catch {
            print("Render failed", error)
            exit(EXIT_FAILURE)
        }
    }
}
#endif
