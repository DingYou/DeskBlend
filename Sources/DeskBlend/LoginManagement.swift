import AppKit
import LoginKit
import Observation
import PersonalSetupKit
import ServiceManagement

struct LoginInstallation: Equatable {
    let personal: Bool
    let state: LoginManagement.Installation
    var agentPending = false
    var plan: PersonalPlan?
    var problem: String?
    var agent: URL {
        personal ? PersonalPaths.system.agent : URL(fileURLWithPath: LoginRPC.agent, isDirectory: true)
    }
    static var service: SMAppService { SMAppService.daemon(plistName: LoginRPC.plist) }

    static func personalInstallation(_ plan: PersonalPlan, pending: Bool = false, agentPending: Bool = false) -> Self {
        let state: LoginManagement.Installation = switch plan.primary {
        case .install: .missing
        case .upgrade: .upgrade
        case .repair, .uninstall: .repair
        case nil: pending ? .pending : .enabled
        }
        return Self(personal: true, state: state, agentPending: agentPending, plan: plan)
    }

    static func inspect() -> Self {
        let paths = PersonalPaths.system
        let personal = Bundle.main.object(forInfoDictionaryKey: "DeskBlendPersonal") as? Bool == true
        let present = [paths.directory, paths.agentPlist, paths.daemonPlist].contains {
            FileManager.default.fileExists(atPath: $0.path)
        }
        if personal || present {
            guard personal else {
                return Self(personal: false, state: .damaged, problem: "当前应用缺少管理工具。请从完整的 DeskBlend 压缩包重新安装应用。")
            }
            let plan: PersonalPlan
            do { plan = try PersonalAdministration.plan() }
            catch {
                return Self(personal: true, state: (error as? SetupError) == .controller ? .misplaced : .damaged,
                            problem: (error as? SetupError ?? .package).localizedDescription)
            }
            if plan.primary != nil { return personalInstallation(plan) }
            // Legacy status may be unknown before the first LoginWindow launch.
            // Only an authenticated XPC response can establish that the broker is usable.
            let service = SMAppService.statusForLegacyPlist(at: paths.daemonPlist)
            let agent = SMAppService.statusForLegacyPlist(at: paths.agentPlist)
            return personalInstallation(plan, pending: service == .requiresApproval, agentPending: agent == .requiresApproval)
        }
        guard formalValid() else { return Self(personal: false, state: .missing) }
        let state: LoginManagement.Installation = switch service.status {
        case .notRegistered: .off
        case .requiresApproval: .pending
        case .enabled: .enabled
        default: .damaged
        }
        return Self(personal: false, state: state,
                    agentPending: SMAppService.statusForLegacyPlist(at: URL(fileURLWithPath: LoginRPC.agentPlist)) == .requiresApproval)
    }

    static func valid() -> Bool {
        let state = inspect().state
        return [.enabled, .pending, .off].contains(state)
    }

    private static func formalValid() -> Bool {
        let agent = URL(fileURLWithPath: LoginRPC.agent, isDirectory: true)
        guard Bundle.main.bundleURL.standardizedFileURL.path == "/Applications/DeskBlend.app",
              let team = LoginSigning.verifiedTeam(role: .controller),
              LoginSigning.verifies(agent, role: .agent, team: team),
              LoginSigning.verifies(Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/DeskBlendService"),
                                    role: .daemon, team: team),
              let attributes = try? FileManager.default.attributesOfItem(atPath: LoginRPC.agentPlist),
              (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == 0,
              let mode = attributes[.posixPermissions] as? NSNumber, mode.intValue & 0o022 == 0,
              let data = try? Data(contentsOf: URL(fileURLWithPath: LoginRPC.agentPlist)),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              plist["LimitLoadToSessionType"] as? String == "LoginWindow",
              plist["Label"] as? String == LoginRole.agent.identifier,
              plist["ProgramArguments"] as? [String] == [LoginRPC.agent + "/Contents/MacOS/DeskBlendLogin"]
        else { return false }
        return true
    }
}

@MainActor @Observable
final class LoginManagement {
    enum Installation: String, Sendable {
        case missing = "未安装"
        case misplaced = "请移至应用程序"
        case upgrade = "可升级"
        case repair = "需修复"
        case damaged = "组件不匹配"
        case off = "未注册"
        case pending = "等待系统批准"
        case enabled = "服务已连接"
        case unavailable = "无法连接"
        case keychain = "钥匙串访问失败"
        case denied = "无管理权限"
    }
    private let links: Connections
    private let defaults: UserDefaults?
    private let retryKey = "loginService.pendingRevocation"
    private let modeCheckKey = "loginService.pendingModeCheck"
    @ObservationIgnored private var revocationNotice: String?
    typealias Operation = (LoginRequest) async -> LoginReply
    @ObservationIgnored var operation: Operation?
    @ObservationIgnored var inspect: () -> LoginInstallation = { LoginInstallation.inspect() }
    @ObservationIgnored var executeSetup: (@MainActor (PersonalAction, PersonalPlan) async throws -> SetupResult)?
    @ObservationIgnored var setupBlocker: ((PersonalAction) -> String?)?
    @ObservationIgnored var setupControl: () -> SetupControl? = { .local }
    @ObservationIgnored var prepareForSetup: () -> Void = {}
    @ObservationIgnored var finishSetup: () -> Void = {}
    private(set) var upgrade: ServiceUpgrade?
    // This is a short-lived eligibility check, not a credential or a stored consent.
    private var renewal: (peer: String, mode: LinkMode, identity: PersonalIdentity)?
    var managementBlocker: String? { blocker(for: setupAction ?? .install) }
    private func blocker(for action: PersonalAction) -> String? {
        if let setupBlocker { return setupBlocker(action) }
        return settingsAllowed() ? nil : "请在已解锁的桌面确认操作。"
    }
    func canManage(_ action: PersonalAction? = nil) -> Bool {
        !busy && managing == nil && blocker(for: action ?? setupAction ?? .install) == nil
    }
    private var managementOrigin: SetupControl?
    var keepsSetupInput: Bool {
        guard managing != nil, case .remote(_, let pin, let mode) = managementOrigin else { return false }
        return links.supportsAccess && links.online?.pin == pin && links.trusted?.pin == pin && links.mode == mode
    }
    func invalidateUpgrade() {
        managementOrigin = nil
        upgrade = nil
        renewal = nil
    }
    var canRenew: Bool {
        guard let renewal, !retiring, !checkingMode, !enrolled, managing == nil, permitted(),
              installation == .enabled, !agentPending, setupPlan?.identity == renewal.identity,
              case .remote(_, let pin, let mode) = setupControl() else { return false }
        return pin == renewal.peer && mode == renewal.mode && links.trusted?.pin == pin &&
            links.online?.pin == pin && links.mode == mode && links.supportsAccess
    }
    var canCheckPermissions: Bool { settingsAllowed() && permitted() && setupControl() != nil }
    private var backend: Operation? {
        if let operation { return operation }
        guard let client = LoginServiceClient(role: .controller) else { return nil }
        return { await client.send($0) }
    }
    @ObservationIgnored var permitted: () -> Bool = { false }
    @ObservationIgnored var settingsAllowed: () -> Bool = { true }
    @ObservationIgnored var changed: (() -> Void)?
    @ObservationIgnored private var rejected = false
    // A failed XPC request cannot turn a verified installation into a missing one.
    private var components = LoginInstallation(personal: false, state: .missing)
    private var connection: Installation = .unavailable
    var installation: Installation { components.state == .enabled ? connection : components.state }
    var personal: Bool { components.personal }
    var agentPending: Bool { components.agentPending }
    var setupPlan: PersonalPlan? { components.plan }
    var canUninstall: Bool {
        personal && setupPlan?.permits(.uninstall) == true
    }
    private(set) var managing: PersonalAction?
    private(set) var setupNotice: String?
    var setupVersion: String? { setupPlan?.installed?.version }
    var setupAction: PersonalAction? {
        guard personal, let plan = setupPlan else { return nil }
        if let action = plan.primary { return action }
        return installation == .unavailable && plan.permits(.repair) ? .repair : nil
    }
    private(set) var diagnosis: LoginCheck?
    private(set) var diagnosisFailed = false
    private(set) var profile: LoginProfile?
    private(set) var busy = false
    private(set) var issue: String?
    private(set) var retiring = false
    private(set) var checkingMode = false

    init(links: Connections, defaults: UserDefaults?) {
        self.links = links
        self.defaults = defaults
        retiring = defaults?.bool(forKey: retryKey) ?? false
        checkingMode = defaults?.bool(forKey: modeCheckKey) ?? false
        if retiring { issue = "还有待撤销的系统授权。请恢复原安装并刷新。" }
    }

    var remotePin: String? {
        guard !rejected, let pin = links.trusted?.access?.serverPin, LoginProfile.validPin(pin),
              pin != links.localPin && pin != links.trusted?.pin else { return nil }
        return pin
    }
    var enrolled: Bool { profile != nil }
    var matching: Bool {
        guard let profile, let peer = links.trusted else { return false }
        return profile.peer == peer.pin && profile.mode == links.mode && profile.id == peer.access?.localLoginID
    }
    // The discovery transport is optional and its mode can be stale. Always
    // compare the owner's grant with the durable choice, even on a cold start.
    private func modeChanged(for grant: LoginProfile) -> Bool {
        guard let desired = LinkMode.saved(in: defaults) else { return false }
        return grant.mode != desired
    }
    private func matchesUpgradeGrant(_ grant: LoginProfile?, priorID: UUID?) -> Bool {
        guard links.trusted?.access?.localLoginID == priorID else { return false }
        guard let grant else { return priorID == nil }
        return !retiring && !checkingMode && grant.owner == getuid() && grant.id == priorID &&
            grant.peer == links.trusted?.pin && grant.mode == links.mode && !modeChanged(for: grant)
    }
    private var requiresRevocation: Bool {
        guard let profile else { return false }
        return modeChanged(for: profile) || (links.controllerIdentity != nil && !matching)
    }
    func reconcileEnrollment() {
        guard !retiring, requiresRevocation else { return }
        beginRevocation()
    }
    private func finishModeCheck() {
        guard checkingMode else { return }
        checkingMode = false
        defaults?.removeObject(forKey: modeCheckKey)
    }
    private func retirement(_ pending: Bool) {
        retiring = pending
        finishModeCheck()
        if pending { defaults?.set(true, forKey: retryKey); return }
        defaults?.removeObject(forKey: retryKey)
        if let revocationNotice, links.error == revocationNotice { links.error = nil }
        revocationNotice = nil
    }
    private func failedRevocation(_ message: String, state: Installation = .unavailable) {
        connection = state
        issue = message
        revocationNotice = message
        links.error = message
    }

    func refresh() async {
        guard !busy, permitted() else { return }
        setupNotice = nil
        let snapshot = inspect()
        components = snapshot
        if snapshot.plan?.identity != renewal?.identity || snapshot.plan?.primary != nil { renewal = nil }
        diagnosis = nil
        diagnosisFailed = false
        issue = snapshot.problem ?? (retiring ? "登录授权尚未确认撤销。请恢复服务并刷新。" : nil)
        guard snapshot.state == .enabled, let operation = backend else {
            connection = snapshot.plan == nil ? .damaged : .unavailable
            profile = nil
            announce()
            return
        }
        if retiring { await revoke(); return }
        busy = true
        let result = await operation(.status)
        var checkError: String?
        if case .status(let current?) = result, !retiring, permitted(), !modeChanged(for: current) {
            switch await operation(.diagnosis(current.id)) {
            case .diagnosis(let check): diagnosis = check
            case .keychain(let status): checkError = Self.keychainIssue(status)
            case .denied: checkError = "没有读取自检记录的权限。请核对原授权账户和设备后刷新。"
            default: checkError = "读取自检记录时服务未响应。请检查后台项目并刷新。"
            }
        }
        busy = false
        if retiring { await revoke(); return }
        guard permitted() else { profile = nil; diagnosis = nil; return }
        if case .status(let value) = result {
            connection = .enabled
            profile = value
            if value != nil { renewal = nil }
            diagnosisFailed = checkError != nil
            issue = checkError
            if value == nil, links.trusted?.access?.localLoginID != nil {
                links.clearLocalLoginID()
            }
            if requiresRevocation {
                await revoke()
                return
            }
            finishModeCheck()
        } else {
            profile = nil
            connection = result == .denied ? .denied : .unavailable
            report(result)
        }
        announce()
    }

    /// The authenticated tool starts the handoff only after administrator consent.
    func manage(_ action: PersonalAction, confirmed: PersonalPlan, source: SetupControl? = nil) async {
        guard !busy, managing == nil, permitted(), personal,
              confirmed.permits(action), action == setupAction || (action == .uninstall && canUninstall) else { return }
        if let blocker = blocker(for: action) {
            issue = blocker
            return
        }
        guard let origin = setupControl(), origin == source || (source == nil && origin == .local) else {
            issue = "控制会话已变化，请重新确认。"
            return
        }
        guard setupPlan == confirmed, inspect().plan == confirmed else {
            await refresh()
            issue = SetupError.changed.localizedDescription
            return
        }
        let priorID = links.trusted?.access?.localLoginID
        busy = true
        if action == .upgrade {
            // The original receipt only trusts the old controller. Bind this
            // session now and check the grant under the transitional receipt.
            let id = UUID()
            let peer = links.trusted?.pin
            let mode = links.mode
            upgrade = ServiceUpgrade(id: id, origin: origin, matchesGrant: { [weak self] grant in
                self?.matchesUpgradeGrant(grant, priorID: priorID) == true
            }) { [weak self] in
                guard let self else { return false }
                return self.managing == .upgrade && self.upgrade?.id == id && self.permitted() &&
                    self.setupControl() == origin && self.links.trusted?.pin == peer && self.links.mode == mode
            }
        }
        managementOrigin = origin
        managing = action
        defer {
            upgrade = nil
            managementOrigin = nil
            managing = nil
            finishSetup()
        }
        prepareForSetup()
        setupNotice = nil
        issue = nil
        let result: SetupResult
        do {
            if let executeSetup { result = try await executeSetup(action, confirmed) }
            else { result = try await PersonalAdministration.perform(action, confirmed: confirmed, upgrade: upgrade) }
        } catch {
            busy = false
            let reason = error as? SetupError ?? .interrupted
            if reason == .cancelled {
                setupNotice = reason.localizedDescription
                if retiring { await revoke() }
            } else {
                await refresh()
                issue = (error as? UpgradeFailure)?.localizedDescription ?? reason.localizedDescription
            }
            return
        }
        busy = false
        if result == .installed || result == .updated || result == .removed {
            renewal = nil
            let retainedGrant: LoginProfile? = if result == .updated, let prior = upgrade?.previous,
                matchesUpgradeGrant(prior, priorID: priorID) { prior } else { nil }
            profile = retainedGrant
            diagnosis = nil
            diagnosisFailed = false
            retirement(false)
            if retainedGrant == nil { links.clearLocalLoginID() }
            announce()
        }
        await refresh()
        let expected = action == .uninstall ? setupPlan?.primary == .install :
            setupPlan?.installed?.pins == confirmed.identity.pins && setupPlan?.installed?.complete == true
        guard permitted(), expected else { issue = SetupError.interrupted.localizedDescription; return }
        if action == .upgrade && (installation != .enabled || agentPending) {
            setupNotice = "后台组件已更新。"
            if installation == .pending || agentPending { issue = "请批准后台项目，刷新后再检查接收端权限。" }
            else if issue == nil { issue = "尚未确认新服务连接，请检查后台项目并刷新。" }
            return
        }
        if result == .reloaded && installation != .enabled {
            if issue == nil { issue = "后台服务尚未确认连接。请检查后台项目并刷新。" }
            return
        }
        setupNotice = result.rawValue
    }

    func register() async {
        guard !busy, permitted(), settingsAllowed(), !personal, installation == .off,
              LoginInstallation.inspect().state == .off else { return }
        do {
            try LoginInstallation.service.register()
            await refresh()
        } catch { issue = "注册失败，请核对安装包签名、公证与后台项目权限。" }
    }
    func removeService() async {
        guard permitted(), settingsAllowed(), !busy, !personal, [.enabled, .pending].contains(installation),
              !LoginInstallation.inspect().personal else { return }
        if installation == .enabled { await revoke() }
        guard !busy, !retiring, profile == nil else { return }
        do {
            try await LoginInstallation.service.unregister()
            await refresh()
        } catch { issue = "注销服务失败，请检查系统设置中的后台项目。" }
    }
    @ObservationIgnored var openPermissions: @MainActor (URL) async throws -> Void = { url in
        let config = NSWorkspace.OpenConfiguration()
        config.arguments = ["--permissions"]
        config.createsNewApplicationInstance = true
        _ = try await NSWorkspace.shared.openApplication(at: url, configuration: config)
    }
    func checkPermissions() async {
        guard !busy, permitted(), canCheckPermissions else { return }
        let snapshot = inspect()
        guard snapshot.state == .enabled, !snapshot.agentPending, snapshot.plan == setupPlan else { await refresh(); return }
        do { try await openPermissions(snapshot.agent) }
        catch { issue = "无法打开登录接收端，请检查安装位置和系统策略。" }
    }

    func enable(source: SetupControl? = nil) async {
        guard !busy, !retiring, permitted(), let origin = setupControl(),
              source == nil || origin == source, links.supportsAccess, let pin = links.trusted?.pin else { return }
        let remote = origin != .local
        guard settingsAllowed(), !remote || (source != nil && !checkingMode && !enrolled &&
              installation == .enabled && !agentPending) else { return }
        let snapshot = inspect()
        guard snapshot.state == .enabled, !snapshot.agentPending, !remote || snapshot.plan == setupPlan,
              let operation = backend else {
            await refresh()
            return
        }
        components = snapshot
        busy = true
        let mode = links.mode
        let result = await operation(.grant(pin, mode))
        busy = false
        guard case .status(let current?) = result else {
            report(result)
            if retiring || result == .unavailable { await revoke() }
            else if case .keychain = result { announce() }
            return
        }
        let validConsent = setupControl() == origin && settingsAllowed() &&
            (!remote || (!checkingMode && current.owner == getuid() && !modeChanged(for: current)))
        renewal = nil
        profile = current
        connection = .enabled
        diagnosis = nil
        diagnosisFailed = false
        guard !retiring, current.peer == pin, current.mode == mode, links.trusted?.pin == pin,
              links.mode == mode, links.supportsAccess, permitted(), validConsent,
              links.updateAccess({ $0.localLoginID = current.id }) else { await revoke(); return }
        issue = nil
        announce()
    }
    func revoke() async {
        renewal = nil
        retirement(true)
        if busy { return }
        guard let operation = backend else {
            failedRevocation("请恢复匹配的安装并完成撤销。")
            announce()
            return
        }
        busy = true
        let result = await operation(.revoke)
        busy = false
        if case .status(nil) = result {
            profile = nil
            connection = .enabled
            diagnosis = nil
            diagnosisFailed = false
            issue = nil
            links.clearLocalLoginID()
            retirement(false)
        } else if result == .denied {
            failedRevocation("撤销未获批准。请使用原授权管理员账户重试。", state: .denied)
        } else if case .keychain(let status) = result {
            failedRevocation("授权尚未确认撤销。" + Self.keychainIssue(status), state: .keychain)
        } else {
            failedRevocation("系统服务尚未确认撤销。请恢复服务并刷新。")
        }
        announce()
    }
    private func beginRevocation() {
        retirement(true)
        Task { if retiring { await revoke() } }
    }
    func modeDidChange() {
        invalidateUpgrade()
        if enrolled || busy || links.trusted?.access?.localLoginID != nil {
            beginRevocation()
        } else if !retiring, ![.enabled, .missing, .off].contains(installation) {
            checkingMode = true
            defaults?.set(true, forKey: modeCheckKey)
        }
    }
    func forget(hadGrant: Bool) {
        invalidateUpgrade()
        rejected = false
        guard hadGrant || profile != nil || busy || installation == .enabled || installation == .pending else { return }
        beginRevocation()
    }
    func announce() {
        guard links.supportsAccess, permitted() else { return }
        let server = matching && !retiring && !agentPending ? profile?.server : nil
        links.publish(.access(.machine(server)))
    }
    func receive(_ pin: String?) {
        guard links.supportsAccess, permitted() else { return }
        if let pin, !LoginProfile.validPin(pin) || pin == links.localPin || pin == links.trusted?.pin { return }
        guard pin != links.trusted?.access?.serverPin || rejected else { return }
        rejected = !links.updateAccess { $0.serverPin = pin }
        changed?()
    }
    private static func keychainIssue(_ status: Int32) -> String {
        "登录服务无法访问系统钥匙串（系统错误 \(status)）。请核对服务签名和原授权，保留现有组件。"
    }
    private func report(_ result: LoginReply?) {
        if case .keychain(let status) = result {
            connection = .keychain
            profile = nil
            issue = Self.keychainIssue(status)
            return
        }
        issue = result == .denied ? "只有本机当前管理员及原授权账户可以管理此设备。" :
            "系统服务未响应。请检查后台项目批准状态，再刷新。"
    }
}
