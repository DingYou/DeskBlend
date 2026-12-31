import AppKit
import Carbon.HIToolbox
import LoginKit
import SwiftUI

/// This view is a local first responder. It never asks AppKit for characters,
/// accepts pasted text or installs a keyboard monitor.
@MainActor
final class LoginPad: NSView {
    weak var access: AccessCenter?
    var lostFocus: (() -> Void)?
    var pointer: LockPointer?
    var ready = false
    var becameReady: (() -> Void)?
    private var unsent = false
    private var lastMove: TimeInterval = 0

    override var acceptsFirstResponder: Bool { true }
    override var isFlipped: Bool { true }
    override func resignFirstResponder() -> Bool {
        lostFocus?()
        return super.resignFirstResponder()
    }
    static func action(code: UInt16, flags: NSEvent.ModifierFlags, repeatKey: Bool) -> LoginAction? {
        guard !repeatKey, flags.intersection([.command, .control]).isEmpty else { return nil }
        var bits: UInt8 = 0
        if flags.contains(.shift) { bits |= 1 }
        if flags.contains(.option) { bits |= 2 }
        if flags.contains(.capsLock) { bits |= 4 }
        let action = LoginAction.key(code, bits)
        return action.valid ? action : nil
    }
    override func keyDown(with event: NSEvent) {
        guard let access else { return }
        if event.keyCode == 53 {
            if access.control.engaged { access.control.cancel() } else { lostFocus?() }
            return
        }
        guard let action = Self.action(code: event.keyCode, flags: event.modifierFlags,
                                       repeatKey: event.isARepeat) else { return }
        // The peer can acknowledge the session between two panel refreshes.
        // Position the pointer before the first key without queuing pending input.
        if pointer != nil && !ready { refreshPointer() }
        access.control.perform(action, now: access.now)
    }
    override func keyUp(with event: NSEvent) {}
    override func mouseDown(with event: NSEvent) { forward(event, click: true) }
    override func mouseMoved(with event: NSEvent) { forward(event, click: false) }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.activeInKeyWindow, .inVisibleRect, .mouseMoved],
                                       owner: self, userInfo: nil))
    }
    private func forward(_ event: NSEvent, click: Bool) {
        guard let access, access.control.active, bounds.width > 0, bounds.height > 0 else { return }
        if let pointer {
            if !ready { refreshPointer() }
            guard ready else { return }
            let now = access.now
            let send = click || now - lastMove >= 1 / 60.0
            unsent = !send
            if send { lastMove = now }
            let delta = click ? CGPoint.zero : CGPoint(x: event.deltaX, y: event.deltaY)
            pointer.move(delta, click: click, control: access.control, now: now, post: send)
            return
        }
        let point = convert(event.locationInWindow, from: nil)
        guard bounds.contains(point), click || access.now - lastMove > 1 / 60.0 else { return }
        lastMove = access.now
        access.control.perform(.pointer(point.x / bounds.width, point.y / bounds.height, click: click),
                               now: access.now)
    }

    func refreshPointer() {
        guard let access, let pointer, access.control.active else { return }
        let now = access.now
        guard !ready || (unsent && now - lastMove >= 1 / 60.0) else { return }
        pointer.move(.zero, click: false, control: access.control, now: now)
        guard access.control.active else { return }
        lastMove = now
        if !ready { becameReady?() }
        ready = true
        unsent = false
    }
}

private final class EdgePanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

@MainActor @Observable final class EdgePrompt {
    static let readyMessage = "可直接输入，请确认对端焦点"
    var message = "正在等待对端确认…"
    var stopped = false
}

struct LockEdgeBanner: View {
    let peer: String
    let prompt: EdgePrompt
    let pad: LoginPad

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: prompt.stopped ? "lock.fill" : "lock.open.fill")
                .font(.title2).foregroundStyle(prompt.stopped ? Color.secondary : Theme.teal)
            VStack(alignment: .leading, spacing: 3) {
                Text(peer + " · 锁屏主屏").font(.headline).lineLimit(1).truncationMode(.middle)
                Text(prompt.message).font(.callout).lineLimit(1)
            }
            Spacer(minLength: 4)
            if !prompt.stopped { Text("滑回或按 Esc").font(.caption).foregroundStyle(.secondary) }
        }
        .padding(.horizontal, 16).frame(width: 380, height: 68)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
        .overlay { PadView(pad: pad).frame(maxWidth: .infinity, maxHeight: .infinity) }
    }
}

@MainActor
protocol LoginWindowPresenting: AnyObject {
    var isPresented: Bool { get }
    func showEdge(peer: TrustedPeer, pointer: LockPointer)
    func stopEdge()
    func show(peer: TrustedPeer)
}

@MainActor
final class LoginWindowController: NSObject, NSWindowDelegate, LoginWindowPresenting {
    private let access: AccessCenter
    private let windows: WindowPresence
    private weak var pad: LoginPad?
    private var window: NSWindow?
    private var secure = false
    private var target: String?
    private let cursor = CursorHold()
    private var origin: CGPoint?
    private var previous: NSRunningApplication?
    private var prompt: EdgePrompt?
    private var edgeTask: Task<Void, Never>?
    var isPresented: Bool { window != nil }

    init(access: AccessCenter, windows: WindowPresence) {
        self.access = access
        self.windows = windows
        super.init()
        access.inForeground = { [weak self] in
            guard let self, let window = self.window, let pad = self.pad else { return false }
            return self.secure && (pad.pointer == nil || (self.cursor.held && self.access.edgeOffer != nil)) &&
                   NSApp.isActive && window.isKeyWindow && window.isVisible &&
                   window.firstResponder === pad && self.access.links.trusted?.pin == self.target
        }
        access.control.ended = { [weak self] in self?.finish() }
    }

    func showEdge(peer: TrustedPeer, pointer: LockPointer) {
        guard window == nil, let offer = access.edgeOffer,
              let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }),
              let location = CGEvent(source: nil)?.location else { return }
        access.control.clearStopReason()
        let state = EdgePrompt()
        prompt = state
        origin = location
        previous = NSApp.isActive ? nil : NSWorkspace.shared.frontmostApplication
        target = peer.pin
        let pad = LoginPad(frame: .zero)
        pad.access = access
        pad.pointer = pointer
        pad.lostFocus = { [weak self] in self?.stop() }
        pad.becameReady = { state.message = EdgePrompt.readyMessage }
        self.pad = pad
        let rect = CGRect(x: screen.visibleFrame.midX - 190, y: screen.visibleFrame.maxY - 94, width: 380, height: 68)
        let panel = EdgePanel(contentRect: rect, styleMask: [.borderless], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.level = .floating
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.acceptsMouseMovedEvents = true
        panel.delegate = self
        panel.contentView = NSHostingView(rootView: LockEdgeBanner(peer: peer.name, prompt: state, pad: pad))
        window = panel
        windows.beginPointerActivation(usingPrompt: true)
        windows.willShow(panel)
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        let deadline = access.now + 1
        edgeTask = Task { [weak self, weak panel] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(30))
                guard let self, let panel, self.window === panel, !Task.isCancelled else { return }
                guard self.access.edgeOffer == offer,
                      self.access.console() == .desktop, self.access.localControl(),
                      self.access.links.online?.pin == peer.pin else { self.stop(); return }
                if !self.secure {
                    guard self.access.now < deadline else { self.stop(); return }
                    guard panel.isKeyWindow, NSApp.isActive, pad.window === panel else { continue }
                    let frame = panel.frame
                    let center = CGPoint(x: frame.midX, y: CGDisplayBounds(CGMainDisplayID()).height - frame.midY)
                    guard Permissions.current().ready, NSEvent.pressedMouseButtons == 0,
                          self.cursor.acquire(at: center) else { self.stop(); return }
                    self.start()
                    guard self.access.control.engaged else { self.stop(); return }
                }
                guard self.cursor.held, self.access.inForeground(), IsSecureEventInputEnabled(),
                      Permissions.current().missing.isEmpty else {
                    self.stop(); return
                }
                pad.refreshPointer()
            }
        }
    }

    func stopEdge() {
        if prompt != nil { stop() }
    }

    private func finish() {
        endSecureInput()
        guard let state = prompt, let panel = window else { return }
        prompt = nil
        edgeTask?.cancel()
        edgeTask = nil
        let destination = pad?.pointer?.returnTarget
        // The stopped banner outlives the session. Its delayed close must
        // not cancel or send input to a newly opened session.
        pad?.lostFocus = nil
        pad?.access = nil
        pad?.ready = false
        cursor.release(to: destination ?? origin)
        origin = nil
        state.stopped = true
        state.message = destination == nil ? LoginControllerView.reason(access.control.stopReason) : "已回到本机"
        panel.ignoresMouseEvents = true
        panel.delegate = nil
        window = nil
        target = nil
        if let previous, NSApp.isActive && !previous.isTerminated {
            NSApp.yieldActivation(to: previous)
            previous.activate(from: .current, options: [])
        }
        previous = nil
        panel.resignKey()
        windows.endPointerActivation()
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1300))
            panel.close()
        }
    }

    func show(peer: TrustedPeer) {
        window?.close()
        access.control.clearStopReason()
        target = peer.pin
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 524, height: 408),
                           styleMask: [.titled, .closable], backing: .buffered, defer: false)
        win.title = "DeskBlend · 受限输入"
        win.isReleasedWhenClosed = false
        win.delegate = self
        win.acceptsMouseMovedEvents = true
        let pad = LoginPad(frame: .zero)
        pad.access = access
        pad.lostFocus = { [weak self] in self?.stop() }
        self.pad = pad
        win.contentView = NSHostingView(rootView: LoginControllerView(access: access, target: peer,
            pad: pad, start: { [weak self] in self?.start() }, close: { [weak self] in self?.window?.close() }))
        window = win
        win.center()
        windows.willShow(win)
        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
    }
    private func start() {
        guard let window, let pad, window.isKeyWindow, NSApp.isActive, !access.control.engaged,
              access.control.offer != nil, target == access.links.trusted?.pin, !secure,
              window.makeFirstResponder(pad), !IsSecureEventInputEnabled(),
              EnableSecureEventInput() == noErr else { NSSound.beep(); return }
        secure = true
        access.control.begin(now: access.now)
        if !access.control.engaged { endSecureInput() }
    }
    private func endSecureInput() {
        guard secure else { return }
        secure = false
        DisableSecureEventInput()
    }
    func stop() {
        access.control.cancel(.focus)
        finish()
    }
    func windowDidResignKey(_ notification: Notification) { stop() }
    func windowWillClose(_ notification: Notification) {
        stop()
        target = nil
        window = nil
    }
}

private struct PadView: NSViewRepresentable {
    let pad: LoginPad
    func makeNSView(context: Context) -> LoginPad { pad }
    func updateNSView(_ nsView: LoginPad, context: Context) {}
}

struct LoginControllerView: View {
    let access: AccessCenter
    let target: TrustedPeer
    let pad: LoginPad
    let start: () -> Void
    let close: () -> Void

    private var instruction: String {
        let control = access.control
        if control.active { return "请看对端屏幕，确认焦点后输入" }
        if control.pending { return "正在等待对端确认…" }
        if control.stopReason == nil && control.offer != nil { return "确认设备后，点击「开始输入」" }
        return Self.reason(control.stopReason)
    }

    static func reason(_ reason: LoginStopReason?) -> String {
        switch reason {
        case .localActivity: return "对端有本地操作或无法确认空闲，已停止"
        case .unavailable: return "连接或对端状态已改变，请重新确认"
        case .timeout: return "控制连接超时，请检查两端连接"
        case .expired: return "输入闲置或达到时限，请重新开始"
        case .rejected: return "输入过快或顺序异常，已停止"
        case .posting: return "对端无法投递输入，请检查对端权限"
        case .focus: return "控制窗口失去焦点，已停止输入"
        case .submitted: return "已发送回车，请查看对端屏幕"
        case nil: return "输入已停止，请查看对端屏幕"
        }
    }

    var body: some View {
        let control = access.control
        VStack(spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(target.name).font(.title2.bold()).lineLimit(1)
                    Text(String(target.pin.prefix(10)).uppercased()).font(.caption.monospaced()).foregroundStyle(.secondary)
                }
                Spacer()
                if let rtt = control.roundTripMS {
                    Text(Latency.format(rtt) + " ms").monospacedDigit().foregroundStyle(.secondary)
                        .help("当前受限控制通道的往返时间")
                }
                Badge(title: control.active ? "正在输入" : control.pending ? "正在核对" : "输入已关闭",
                      tint: control.active ? Theme.teal : .secondary)
            }
            ZStack {
                RoundedRectangle(cornerRadius: 14).fill((control.active ? Theme.teal : Theme.blue).opacity(0.08))
                RoundedRectangle(cornerRadius: 14).strokeBorder(control.active ? Theme.teal : Theme.line, lineWidth: 1.5)
                VStack(spacing: 9) {
                    Image(systemName: control.active ? "keyboard.fill" : "lock.shield").font(.largeTitle)
                    Text(instruction)
                        .font(.headline)
                    Text("在此区域移动或单击，位置对应对端主屏幕。").foregroundStyle(.secondary)
                }.allowsHitTesting(false)
                PadView(pad: pad)
            }
            Text("仅发送单次按键和主键点按，不支持粘贴或快捷键。回车、Esc、切换窗口或 30 秒无操作会结束控制。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("关闭", action: close)
                Spacer()
                if control.engaged {
                    Button("停止输入") { control.cancel() }.tint(.red).buttonStyle(.borderedProminent)
                } else {
                    Button("开始输入", action: start).buttonStyle(.borderedProminent)
                        .disabled(control.offer == nil || access.links.trusted?.pin != target.pin)
                }
            }
        }.padding(24).frame(width: 524, height: 408).background(Theme.background)
    }
}
