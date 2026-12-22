import Foundation

/// One calibration per physical screen. Never synthesize an identity baseline
/// or reset all ColorSync profiles. A failed panel cannot block its neighbour.
struct DisplayGammaController {
    private struct Calibration {
        let hardware: PanelID
        let base: GammaRamp
        var applied: GammaRamp
    }
    private struct Panel {
        var state: ColorPanelState
        var model: WhitePointModel
    }

    let access: GammaAccess
    private var panels: [Panel] = []
    // Keep ownership across a temporary unplug. The numeric ID can change.
    private var owned: [String: Calibration] = [:]

    init(access: GammaAccess) { self.access = access }

    mutating func configure(_ screens: [ColorScreen], retry: Bool = false) {
        let profiles = screens.isEmpty ? [] : access.profiles()
        let attached = screens.map(\.hardware)
        let old = panels
        panels = screens.map { screen in
            let profile = PanelEDID.match(screen.hardware, in: profiles, attached: attached)
            var model = WhitePointModel(panel: profile ?? .sRGB)
            let prior = old.first { $0.state.id == screen.id && $0.state.screen.hardware == screen.hardware }
            if let prior, prior.state.screen == screen, prior.state.issue == nil,
               prior.model.panel == model.panel { model = prior.model }
            var issue: GammaIssue? = screen.extendedRange ? .extendedRange : nil
            if !screen.extendedRange, !retry, prior?.state.issue == .conflict { issue = .conflict }
            let state = ColorPanelState(screen: screen, estimated: profile == nil, issue: issue)
            return Panel(state: state, model: model)
        }
        for i in panels.indices where panels[i].state.issue == nil {
            let screen = panels[i].state.screen
            guard let record = owned[screen.id] else { continue }
            guard record.hardware == screen.hardware else {
                owned[screen.id] = nil
                continue
            }
            if let current = access.read(screen), !current.matches(record.applied) {
                owned[screen.id] = nil
                panels[i].model = .init(panel: panels[i].model.panel)
                // A display notification can also come from another colour
                // manager. Never silently adopt its changes as our new base.
                if !retry && !current.matches(record.base) { panels[i].state.issue = .conflict }
            }
        }
    }

    var hasCalibration: Bool { !owned.isEmpty }
    var states: [ColorPanelState] { panels.map(\.state) }
    var transitioning: Bool {
        panels.contains { $0.state.issue == nil && $0.model.displayCCT != $0.model.targetCCT }
    }

    @discardableResult
    mutating func update(_ light: AmbientLight?, options: ColorOptions, dt: TimeInterval) -> [ColorPanelState] {
        guard options.enabled && options.strength > 0, access.canAdjust() else { return restore() }
        for i in panels.indices {
            let screen = panels[i].state.screen
            if let issue = panels[i].state.issue {
                if issue == .restoreFailed { panels[i].state.issue = removeTint(screen) ?? .writeFailed }
                continue
            }
            var model = panels[i].model
            model.target(light, strength: options.strength, trim: options.trim(for: screen.id))
            model.advance(dt: dt)
            panels[i].model = model
            if model.displayCCT == model.panel.nativeCCT {
                panels[i].state.issue = removeTint(screen)
                panels[i].state.kelvin = nil
            } else {
                let issue = apply(model, to: screen)
                if issue != nil, owned[screen.id] != nil {
                    panels[i].state.issue = removeTint(screen) ?? issue
                } else {
                    panels[i].state.issue = issue
                }
                panels[i].state.kelvin = panels[i].state.issue == nil ? Int(model.displayCCT.rounded()) : nil
            }
        }
        return states
    }

    private mutating func apply(_ model: WhitePointModel, to screen: ColorScreen) -> GammaIssue? {
        guard let current = access.read(screen) else { return .readFailed }
        let previous = owned[screen.id]
        if let previous, previous.hardware != screen.hardware || !current.matches(previous.applied) {
            owned[screen.id] = nil
            return .conflict
        }
        let base = previous?.base ?? current
        guard let requested = base.tinted(model.rgbGains()) else { return .writeFailed }
        if requested.matches(current) { return nil }
        guard access.write(screen, requested) else { return .writeFailed }
        // A successful API result alone does not guarantee an effective write.
        owned[screen.id] = Calibration(hardware: screen.hardware, base: base, applied: requested)
        guard let actual = access.read(screen) else { return .writeFailed }
        guard requested.matches(actual) else {
            if let previous, actual.matches(previous.applied) { owned[screen.id] = previous }
            else { owned[screen.id] = nil }
            return .writeFailed
        }
        owned[screen.id]?.applied = actual
        return nil
    }

    private mutating func removeTint(_ screen: ColorScreen) -> GammaIssue? {
        guard let record = owned[screen.id] else { return nil }
        guard record.hardware == screen.hardware, !screen.extendedRange,
              let current = access.read(screen) else { return .restoreFailed }
        guard current.matches(record.applied) else {
            owned[screen.id] = nil
            return current.matches(record.base) ? nil : .conflict
        }
        guard access.write(screen, record.base), access.read(screen)?.matches(record.base) == true
        else { return .restoreFailed }
        owned[screen.id] = nil
        return nil
    }

    @discardableResult
    mutating func restore() -> [ColorPanelState] {
        for i in panels.indices {
            let screen = panels[i].state.screen
            guard !screen.extendedRange else { continue }
            let issue = removeTint(screen)
            panels[i].state.issue = issue
            panels[i].state.kelvin = nil
            panels[i].model = .init(panel: panels[i].model.panel)
        }
        return states
    }
}
