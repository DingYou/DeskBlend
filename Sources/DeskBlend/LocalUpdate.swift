import Foundation
import LoginKit
import PersonalSetupKit

enum UpdateIssue: String, LocalizedError {
    case invalid = "应用不完整、签名无效或路径异常。请从可信来源重新获取完整的安装包。"
    case signer = "两份应用需要使用同一张固定签名证书。请使用与已安装版本相同来源的安装包。"
    case version = "「应用程序」里已安装相同或更新的版本。请从那里打开 DeskBlend。"
    case system = "这个版本不适用于当前 macOS。请检查系统版本。"
    case busy = "检测到正在进行或中断的更新。请查看使用说明中的恢复步骤，保留更新目录。"
    case staging = "无法在「应用程序」中准备新版。请检查写入权限、可用空间和系统设置。"
    case changed = "应用在确认后发生变化，更新已停止。请检查两份应用后重试。"
    case running = "未能确认旧版已安全退出。请检查正在运行的 DeskBlend，稍后重试。"
    case blocked = "旧版正在配对、检测或执行受保护的操作。请解锁桌面并完成这些操作后重试。"
    case transfer = "仍有文件或剪贴板内容正在传输。请等传输完成并保存文件后重试。"
    case restored = "未能完成更新，已重新打开原版本。请检查安装包和系统提示。"
    case manual = "原版本仍在「应用程序」中，请从那里手动打开，并检查系统提示。"
    case recovery = "未能安全回退。已保留 /Applications/.DeskBlend-Update 中的备份，请按使用说明恢复。"

    var errorDescription: String? { rawValue }
}

struct UpdateBuild: Equatable {
    let version: String
    let build: Int
    let minimum: String
    let signer: String?
    let code: String

    static func read(_ app: URL) throws -> Self {
        guard let identity = try? PersonalIdentity.read(app) else { throw UpdateIssue.invalid }
        return Self(version: identity.version, build: identity.build, minimum: identity.minimum,
                    signer: identity.controllerSigner, code: identity.pins.controller)
    }
}

struct UpdatePlan: Equatable {
    let old: UpdateBuild
    let new: UpdateBuild

    func validate() throws {
        guard let signer = old.signer, signer == new.signer else { throw UpdateIssue.signer }
        guard new.build > old.build, new.version.compare(old.version, options: .numeric) != .orderedAscending
        else { throw UpdateIssue.version }
        let parts = new.minimum.split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
        guard (1...3).contains(parts.count), parts.allSatisfy({ ($0 ?? -1) >= 0 }) else { throw UpdateIssue.system }
        let numbers = parts.compactMap { $0 } + [0, 0]
        let minimum = OperatingSystemVersion(majorVersion: numbers[0], minorVersion: numbers[1], patchVersion: numbers[2])
        guard ProcessInfo.processInfo.isOperatingSystemAtLeast(minimum) else { throw UpdateIssue.system }
    }
}

@MainActor struct LocalUpdate {
    static let installed = PersonalPaths.system.controller
    let source: URL
    let target: URL
    var read: (URL) throws -> UpdateBuild = UpdateBuild.read
    static func workDirectory(for target: URL) -> URL {
        target.deletingLastPathComponent().appendingPathComponent(".DeskBlend-Update")
    }
    var directory: URL { Self.workDirectory(for: target) }
    var staged: URL { directory.appendingPathComponent("DeskBlend.app") }

    func plan() throws -> UpdatePlan {
        guard shouldOffer, folderInfo(target) != nil, folderInfo(source) != nil,
              !source.path.hasPrefix(target.path + "/"), !target.path.hasPrefix(source.path + "/")
        else { throw UpdateIssue.invalid }
        let plan = try UpdatePlan(old: read(target), new: read(source))
        try plan.validate()
        return plan
    }

    private func folderInfo(_ url: URL) -> stat? {
        var entry = stat()
        guard lstat(url.path, &entry) == 0, entry.st_mode & S_IFMT == S_IFDIR else { return nil }
        return entry
    }

    // The exclusive directory is both the transaction lock and the on-volume backup.
    // Never remove a directory left by another installer, even after a crash.
    func install(_ plan: UpdatePlan, quit: () async throws -> Void, idle: () -> Bool,
                 open: (UpdateBuild) async throws -> Void) async throws {
        guard (try? self.plan()) == plan else { throw UpdateIssue.changed }
        guard access(target.path, W_OK) == 0 else { throw UpdateIssue.staging }
        guard mkdir(directory.path, 0o700) == 0 else {
            throw errno == EEXIST ? UpdateIssue.busy : UpdateIssue.staging
        }
        guard let created = folderInfo(directory), created.st_uid == getuid(),
              created.st_mode & 0o077 == 0 else { throw UpdateIssue.staging }
        func ownsDirectory() -> Bool {
            guard let current = folderInfo(directory) else { return false }
            return current.st_ino == created.st_ino && current.st_dev == created.st_dev
        }
        let fm = FileManager.default
        var keepBackup = false
        defer { if !keepBackup && ownsDirectory() { try? fm.removeItem(at: directory) } }
        do { try fm.copyItem(at: source, to: staged) } catch { throw UpdateIssue.staging }
        func matches(_ url: URL, _ build: UpdateBuild) -> Bool {
            folderInfo(url) != nil && (try? read(url)) == build
        }
        guard ownsDirectory(), matches(staged, plan.new), matches(target, plan.old) else { throw UpdateIssue.changed }
        try await quit()
        guard idle() else { throw UpdateIssue.running }
        func swap(_ incoming: UpdateBuild, _ outgoing: UpdateBuild) -> Bool {
            ownsDirectory() && matches(staged, incoming) && matches(target, outgoing) && idle() &&
                renamex_np(staged.path, target.path, UInt32(RENAME_SWAP)) == 0
        }
        if swap(plan.new, plan.old) {
            keepBackup = true
            guard ownsDirectory(), matches(target, plan.new), matches(staged, plan.old) else { throw UpdateIssue.recovery }
            do {
                try await open(plan.new)
                keepBackup = false
                return
            } catch {
                // A late or unresponsive launch must not have its bundle moved underneath it.
                guard swap(plan.old, plan.new) else { throw UpdateIssue.recovery }
                keepBackup = false
            }
        }
        guard matches(target, plan.old), idle() else { throw UpdateIssue.changed }
        do { try await open(plan.old) } catch { throw UpdateIssue.manual }
        throw UpdateIssue.restored
    }

    var shouldOffer: Bool {
        var entry = stat()
        return source.resolvingSymlinksInPath().path != target.resolvingSymlinksInPath().path &&
            lstat(target.path, &entry) == 0
    }
}

@MainActor struct UpdateRequest {
    let directory: URL
    let pid: pid_t
    var request: URL { directory.appendingPathComponent("quit-\(pid)") }
    var waiting: URL { directory.appendingPathComponent("wait-\(pid)") }
    var blocked: URL { directory.appendingPathComponent("blocked-\(pid)") }

    // A marker can only veto a normal AppKit quit request. It cannot initiate
    // a quit, select a bundle, or supply a command to the running application.
    func shouldDelay(_ model: AppModel) -> Bool {
        var info = stat()
        guard lstat(directory.path, &info) == 0, info.st_uid == getuid(),
              info.st_mode & S_IFMT == S_IFDIR, info.st_mode & 0o077 == 0,
              lstat(request.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              model.reopenBlocker != nil else { return false }
        let exchange = model.exchange
        let transferring = exchange.transferringFiles || exchange.clipboard.transferring || exchange.files.cleanup.pending
        _ = renamex_np(request.path, (transferring ? waiting : blocked).path, UInt32(RENAME_EXCL))
        return true
    }
}
