import Darwin
import Foundation
import LoginKit

package protocol SetupSystem {
    func loaded() throws -> Bool
    func stop() throws
    func start() throws
    func verifyRetired() throws
}

package enum SetupResult: String, Codable, Sendable {
    case installed = "组件已安装。请检查接收端权限并单独授权对端。"
    case updated = "登录服务已更新，已核对的登录授权保持不变。请检查接收端权限。"
    case current = "登录服务已是相同构建，已有登录授权保持不变。"
    case reloaded = "已重新加载后台服务。"
    case removed = "已移除登录服务和独立登录授权。主应用、普通配对、锁屏设置均保留。"
    case absent = "未安装登录服务。"
}

package struct PersonalInstaller {
    private let paths: PersonalPaths
    private let system: any SetupSystem
    private let fm = FileManager.default
    private let upgrade: UpgradeTransaction?
    package init(paths: PersonalPaths, system: any SetupSystem, upgrade: UpgradeTransaction? = nil) {
        self.upgrade = upgrade
        self.paths = paths
        self.system = system
    }

    private var files: PersonalInventory { PersonalInventory(paths: paths) }
    package func inspect() throws -> InstalledPersonalService? { try files.inspect() }

    /// Offline installs are idempotent. Only a confirmed repair may restart a loaded job.
    package func apply(_ payload: PersonalPayload?) throws -> SetupResult {
        try transact(payload, confirmed: nil, reloadIfCurrent: false)
    }

    package func apply(_ action: PersonalAction, payload: PersonalPayload, confirmed: PersonalPlan) throws -> SetupResult {
        guard confirmed.identity == payload.identity, confirmed.permits(action) else { throw SetupError.changed }
        return try transact(action == .uninstall ? nil : payload, confirmed: confirmed, reloadIfCurrent: action == .repair)
    }

    private func reload(wasLoaded: Bool) throws {
        do {
            if wasLoaded { try system.stop() }
            try startAndWait()
        } catch {
            // A failed bootstrap must not strand a previously registered job.
            // The files and service key are unchanged, so one restore attempt is safe.
            if wasLoaded, (try? system.loaded()) == false { try? startAndWait() }
            throw error
        }
    }

    /// launchd may acknowledge bootstrap before the service appears in its
    /// system-domain registry. Keep the bounded wait here so every setup
    /// implementation gets the same post-start contract.
    private func startAndWait() throws {
        try system.start()
        for _ in 0..<50 {
            if try system.loaded() { return }
            Thread.sleep(forTimeInterval: 0.1)
        }
        guard try system.loaded() else { throw SetupError.system }
    }

    /// Re-check the confirmed state inside the transaction lock, before
    /// unloading any service or touching its authorization.
    private func transact(_ payload: PersonalPayload?, confirmed: PersonalPlan?, reloadIfCurrent: Bool) throws -> SetupResult {
        try files.checkParents()
        guard getuid() == paths.owner, geteuid() == paths.owner,
              paths.owner != 0 || confirmed != nil else { throw SetupError.unauthorized }
        let tx = paths.support.appendingPathComponent(".DeskBlend-Personal.transaction")
        guard mkdir(tx.path, 0o700) == 0 else { throw errno == EEXIST ? SetupError.busy : SetupError.ownership }
        var retain = false
        defer { if !retain { try? fm.removeItem(at: tx) } }
        if payload != nil { try files.checkFormal() }
        let old = try inspect()
        if let confirmed, old != confirmed.installed { throw SetupError.changed }
        if let payload, let old, old.build > payload.identity.build { throw SetupError.newer }
        let loaded = try system.loaded()
        guard old != nil || !loaded else { throw SetupError.conflict }
        if payload == nil && old == nil {
            try system.verifyRetired()
            return .absent
        }
        if let payload, let old, old.complete, old.pins == payload.pins {
            if reloadIfCurrent {
                try reload(wasLoaded: loaded)
                return .reloaded
            }
            if !loaded { try startAndWait() }
            return .current
        }
        let staged = tx.appendingPathComponent("incoming")
        let daemon = tx.appendingPathComponent("service.plist")
        let agent = tx.appendingPathComponent("login.plist")
        if let payload {
            try payload.stage(at: staged)
            try PersonalPayload.write(PersonalPaths.job(.daemon), to: daemon, mode: 0o644)
            try PersonalPayload.write(PersonalPaths.job(.agent), to: agent, mode: 0o644)
        }

        let migrating = confirmed?.primary == .upgrade && payload != nil
        let uninstalling = payload == nil && confirmed != nil
        guard upgrade == nil || migrating || uninstalling else { throw SetupError.changed }
        // System upgrades must never take the offline installer's legacy delete path.
        if migrating && paths.owner == 0 && upgrade == nil { throw UpgradeFailure(.handoff) }
        if let upgrade {
            guard confirmed?.transitionPins != nil, paths.matchesJobs() else { throw UpgradeFailure(.oldService) }
            try upgrade.confirm(.prepare)
        }
        var moves = [(URL, URL)]()
        func move(_ source: URL, _ destination: URL) throws {
            guard renamex_np(source.path, destination.path, UInt32(RENAME_EXCL)) == 0 else { throw SetupError.ownership }
            moves.append((source, destination))
        }
        var stopped = false
        var starting = false
        var stage = UpgradeFailure.Stage.oldService
        do {
            if loaded { try system.stop(); stopped = true }
            if let upgrade, let pins = confirmed?.transitionPins, let old {
                let transitional = tx.appendingPathComponent("transition.json")
                try PersonalPayload.write(JSONEncoder().encode(pins), to: transitional, mode: 0o644)
                try move(paths.receipt, tx.appendingPathComponent("original.json"))
                try move(transitional, paths.receipt)
                guard paths.loadPins() == pins, paths.matchesJobs(), paths.matchesComponents(old.pins) else {
                    throw SetupError.changed
                }
                starting = true
                do { try startAndWait() }
                catch { throw UpgradeFailure(.oldService) }
                try upgrade.confirm(.retire)
                try system.stop()
                guard try !system.loaded(), paths.loadPins() == pins, paths.matchesJobs(),
                      paths.matchesComponents(old.pins) else { throw SetupError.changed }
                starting = false
                try upgrade.verify()
            }
            stage = .replacement
            if old != nil {
                for file in [paths.agentPlist, paths.daemonPlist, paths.directory] where try files.exists(file) {
                    try move(file, tx.appendingPathComponent("old-" + file.lastPathComponent))
                }
            }
            // A service-owned authorization must be removed by that service.
            // The installer only verifies the result after the service stops.
            if upgrade == nil { try system.verifyRetired() }
            guard let payload else { return .removed }
            try move(staged, paths.directory)
            try move(daemon, paths.daemonPlist)
            try move(agent, paths.agentPlist)
            guard let new = try inspect(), new.complete, new.pins == payload.pins else { throw SetupError.package }
            stage = .startup
            starting = true
            try startAndWait()
            // Registration alone does not mean the new process can read the
            // original keychain item. Keep the backup until it proves access.
            if migrating, let upgrade { try upgrade.confirm(.readBack) }
            return old == nil ? .installed : .updated
        } catch {
            // Authorization is stored in the fixed system keychain service and
            // is kept through a validated upgrade. Rollback never recreates it.
            do {
                if starting, try system.loaded() { try system.stop() }
                for (original, destination) in moves.reversed() {
                    guard renamex_np(destination.path, original.path, UInt32(RENAME_EXCL)) == 0 else {
                        throw SetupError.recovery
                    }
                }
                if stopped {
                    do { try startAndWait() }
                    catch { throw SetupError.recovery }
                }
            } catch {
                retain = true
                throw SetupError.recovery
            }
            if var failure = error as? UpgradeFailure {
                failure.restored = old != nil
                throw failure
            }
            if upgrade != nil && (error as? SetupError) == .system {
                throw UpgradeFailure(stage, restored: old != nil)
            }
            throw error
        }
    }
}
