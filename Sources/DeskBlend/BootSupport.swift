import AppKit
import CryptoKit
import LoginKit
import Observation

@MainActor @Observable
final class BootSupport {
    private enum Activity { case idle, refreshing, terminal }

    private let links: Connections
    private(set) var status: BootStatus?
    private var activity = Activity.idle
    var busy: Bool { activity != .idle }
    var preparingTerminal: Bool { activity == .terminal }
    private(set) var feedback: String?
    @ObservationIgnored var allowed: () -> Bool = { false }
    @ObservationIgnored var control: () -> SetupControl? = { .local }
    @ObservationIgnored var prepare: () -> Void = {}
    @ObservationIgnored var openTerminal: (URL) async throws -> Void = { url in
        let terminal = URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app", isDirectory: true)
        _ = try await NSWorkspace.shared.open([url], withApplicationAt: terminal,
                                             configuration: NSWorkspace.OpenConfiguration())
    }
    @ObservationIgnored var inspect: () async -> BootStatus = { await BootStatus.read() }
    @ObservationIgnored var script: () -> URL? = {
        Bundle.main.url(forResource: "AuthorizedRestart", withExtension: "command")
    }

    init(links: Connections) { self.links = links }

    static func verifiedScript(_ data: Data) -> Bool {
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return hash == "4359688d7cb1fe90f0f8b71ac8d5f1fcd40e0287941baf9edf256016c9c8a305"
    }
    var saved: BootContact? { links.trusted?.access?.bootContact }
    var current: BootContact? {
        guard links.mode != .direct, links.supportsAccess, let path = links.exchangePath(),
              path.pin == links.trusted?.pin else { return nil }
        return BootContact(host: path.host, route: path.route, peer: path.pin)
    }
    func saveAddress() {
        guard allowed(), let current else { feedback = "请先在局域网上连接已配对的 Mac。"; return }
        if links.updateAccess({ $0.bootContact = current }) { feedback = "已在本机钥匙串保存当前地址，有效期 14 天。" }
    }
    func forgetAddress() {
        guard allowed() else { return }
        if links.updateAccess({ $0.bootContact = nil }) { feedback = nil }
    }
    func refresh() async {
        guard !busy else { return }
        activity = .refreshing
        defer { activity = .idle }
        status = await inspect()
    }
    func restart(confirmed: Bool, source: SetupControl = .local) async {
        guard confirmed, !busy, allowed(), control() == source else { return }
        activity = .terminal
        defer { activity = .idle }
        status = await inspect()
        guard status?.canRestart == true, allowed(), control() == source else {
            feedback = "设备状态或权限已变化，未发起授权重启。"
            return
        }
        guard let script = script(), script.isFileURL, script.lastPathComponent == "AuthorizedRestart.command",
              FileManager.default.isExecutableFile(atPath: script.path),
              let data = try? Data(contentsOf: script), Self.verifiedScript(data) else {
            feedback = "重启组件缺失或已更改，请从完整应用包启动。"
            return
        }
        await handoff(script)
    }
    func connect(to address: BootContact, account: String, confirmed: Bool, source: SetupControl = .local) async {
        guard confirmed, !busy, allowed(), control() == source, address == saved, let peer = links.trusted,
              address.current(peer: peer.pin, mode: links.mode), let url = address.url(account: account) else { return }
        activity = .terminal
        defer { activity = .idle }
        await handoff(url)
    }
    private func handoff(_ url: URL) async {
        prepare()
        do {
            try await openTerminal(url)
            feedback = "已交给系统终端，请在终端中确认结果。"
        } catch { feedback = "终端未能打开。请检查系统策略或应用包完整性。" }
    }
}
