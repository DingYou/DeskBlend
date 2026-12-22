import Foundation
import Synchronization

/// Serialises calibration and restore operations separately from input and TLS.
/// The main actor submits at most one transition step at a time. Only process
/// termination waits for the queue so a final restore outlives the UI.
final class GammaOutput: @unchecked Sendable {
    private let queue = DispatchQueue(label: "local.deskblend.gamma", qos: .utility)
    private let generation = Mutex(UUID())
    private var driver: DisplayGammaController

    init(access: GammaAccess) { driver = .init(access: access) }

    func draw(screens: [ColorScreen]?, retry: Bool, light: AmbientLight?, options: ColorOptions, dt: TimeInterval,
              done: @escaping @MainActor @Sendable ([ColorPanelState], Bool) -> Void) {
        let token = generation.withLock { $0 }
        queue.async { [self] in
            if let screens { driver.configure(screens, retry: retry) }
            guard generation.withLock({ $0 == token }) else { return }
            let result = driver.update(light, options: options, dt: dt)
            let changing = driver.transitioning
            DispatchQueue.main.async { done(result, changing) }
        }
    }

    func restore(screens: [ColorScreen]?, done: @escaping @MainActor @Sendable ([ColorPanelState], Bool) -> Void) {
        generation.withLock { $0 = UUID() }
        queue.async { [self] in
            if let screens, driver.hasCalibration { driver.configure(screens) }
            let result = driver.restore()
            let pending = driver.hasCalibration
            DispatchQueue.main.async { done(result, pending) }
        }
    }

    func finish() {
        generation.withLock { $0 = UUID() }
        queue.sync { _ = driver.restore() }
    }
}
