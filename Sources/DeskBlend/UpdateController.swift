import AppKit

/// The copy opened from a ZIP or disk image stays alive for the entire swap.
/// It has no AppModel, menu bar item, listeners or microphone of its own.
@MainActor final class UpdateController: NSObject, NSApplicationDelegate {
    private let update: LocalUpdate
    private let message = NSTextField(labelWithString: "")
    private var panel: NSPanel?
    private var installing = false

    init(_ update: LocalUpdate) {
        self.update = update
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Task { await run() }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        installing ? .terminateCancel : .terminateNow
    }

    private func run() async {
        defer {
            installing = false
            panel?.orderOut(nil)
            NSApp.terminate(nil)
        }
        NSApp.activate()
        do {
            let plan = try update.plan()
            let alert = Self.confirmation(plan)
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            installing = true
            showProgress()
            let processes = UpdateProcesses(target: update.target)
            try await update.install(plan, quit: {
                message.stringValue = "正在等待旧版退出…"
                try await processes.quit(plan.old) { message.stringValue = $0 }
            }, idle: processes.idle, open: { build in
                message.stringValue = build == plan.new ? "正在打开新版 DeskBlend…" : "正在恢复原版本…"
                try await processes.open(build)
            })
        } catch {
            panel?.orderOut(nil)
            let alert = NSAlert()
            alert.messageText = error as? UpdateIssue == .recovery ? "请检查 DeskBlend 更新状态" : "DeskBlend 未更新"
            alert.informativeText = (error as? UpdateIssue ?? .staging).localizedDescription
            alert.addButton(withTitle: "好")
            NSApp.activate()
            alert.runModal()
        }
    }

    static func confirmation(_ plan: UpdatePlan) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = "更新 DeskBlend 至 \(plan.new.version)？"
        let from = "\(plan.old.version)（\(plan.old.build)）"
        let to = "\(plan.new.version)（\(plan.new.build)）"
        var detail = "将「应用程序」中的 \(from) 替换为 \(to)，并自动重新打开。配对和设置会保留，共享会短暂中断。"
        detail += plan.old.build < 26
            ? "\n\n旧版无法自动检查传输进度。请先等文件传完，粘贴保存收到的临时文件，再开始更新。"
            : "\n\n更新会等待传输完成。请先粘贴保存收到的临时文件，退出时会清理这些文件。"
        alert.informativeText = detail
        alert.addButton(withTitle: "替换并重新启动")
        alert.addButton(withTitle: "取消").keyEquivalent = "\u{1b}"
        return alert
    }

    private func showProgress() {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 360, height: 78),
                            styleMask: [.titled], backing: .buffered, defer: false)
        panel.title = "正在更新 DeskBlend"
        panel.hidesOnDeactivate = false
        let spinner = NSProgressIndicator(frame: NSRect(x: 22, y: 29, width: 20, height: 20))
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.startAnimation(nil)
        message.frame = NSRect(x: 54, y: 29, width: 290, height: 20)
        message.stringValue = "正在校验并准备新版…"
        panel.contentView?.addSubview(spinner)
        panel.contentView?.addSubview(message)
        panel.center()
        panel.makeKeyAndOrderFront(nil)
        self.panel = panel
    }
}
