import AVFoundation
import SwiftUI

struct AudioPanel: View {
    let model: AppModel
    private var audio: AudioSharing { model.audio }
    private var peer: String { model.links.online?.name ?? model.links.trusted?.name ?? "另一台 Mac" }

    var body: some View {
        if !model.links.supportsAudio || audio.suspended {
            HStack {
                Label(connectionHint, systemImage: "info.circle").fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button("设备连接…") { model.page = .connection }
            }.foregroundStyle(.secondary)
        }
        card(.output)
        card(.input)
        VStack(alignment: .leading, spacing: 7) {
            Label("两台 Mac 分别打开所需的开关。首选和次选在两端同步，首选重新连接后自动切回。", systemImage: "arrow.triangle.2.circlepath")
            Label("在会议软件中选择「DeskBlend 麦克风」。只使用系统默认输入的应用无法使用共享麦克风。", systemImage: "mic")
            if audio.anyEnabled {
                if audio.enabled(.output) {
                    Label("耳机断开后可能自动外放。关闭共享或断线时，声音会回到各自的本机输出。", systemImage: "speaker.wave.2")
                }
                HStack(spacing: 12) {
                    Button("系统音频录制设置…") { openPrivacy("Privacy_ScreenCapture") }
                    if audio.enabled(.input) { Button("麦克风设置…") { openPrivacy("Privacy_Microphone") } }
                    Spacer()
                    Button("重新检测") { audio.retry() }
                }.controlSize(.small).padding(.top, 3)
            }
        }
        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 4)
    }

    private var connectionHint: String {
        if model.links.trusted == nil { return "配对两台 Mac 后即可共享音频，无需登录同一 iCloud 账号。" }
        if model.links.online == nil { return "等待 \(peer) 连接。音频共享将在连接后恢复。" }
        if !model.links.desktopAllowed || audio.suspended { return "请返回已解锁的普通桌面，音频共享已暂停。" }
        return "对端版本尚不支持音频共享，请更新两台 Mac 上的 DeskBlend。"
    }

    private func card(_ side: AudioSide) -> some View {
        let isOutput = side == .output
        let enabled = audio.enabled(side)
        let title = isOutput ? "共享输出" : "共享输入"
        let problem = isOutput ? audio.report.outputProblem : audio.report.inputProblem
        return Panel(padding: 16) {
            VStack(alignment: .leading, spacing: 12) {
                LabeledRow(icon: isOutput ? "speaker.wave.2.fill" : "mic.fill", title: title,
                           detail: detail(side), tint: isOutput ? Theme.blue : Theme.teal) {
                    HStack(spacing: 12) {
                        if enabled { Badge(title: status(side), tint: tint(side)) }
                        Toggle(title, isOn: Binding(get: { audio.enabled(side) },
                                                    set: { audio.setEnabled(side, $0) }))
                            .toggleStyle(.switch).labelsHidden()
                            .disabled(!enabled && (!model.links.supportsAudio || audio.suspended))
                    }
                }
                if enabled {
                    Divider()
                    HStack(spacing: 15) {
                        picker(side, primary: true)
                        picker(side, primary: false)
                    }
                    if isOutput {
                        if let device = audio.selected(.output), device.owner == model.links.localPin {
                            HStack {
                                Label("对端音量", systemImage: "speaker.wave.2")
                                Spacer()
                                Slider(value: Binding(get: { audio.volume }, set: { audio.setVolume($0) }), in: 0...1)
                                    .frame(width: 145).accessibilityLabel("对端音量")
                                Text("\(Int((audio.volume * 100).rounded()))%")
                                    .monospacedDigit().frame(width: 40, alignment: .trailing)
                            }.font(.callout)
                        }
                    } else {
                        HStack(spacing: 12) {
                            Toggle("允许使用本机麦克风", isOn: Binding(get: { audio.allowsLocalMicrophone }, set: changeGrant))
                                .disabled(audio.permissionPending || audio.suspended && !audio.allowsLocalMicrophone)
                            Spacer()
                            Button(action: { audio.setMuted(!audio.muted) }) {
                                Label(audio.muted ? "取消静音" : "麦克风静音",
                                      systemImage: audio.muted ? "mic.fill" : "mic.slash")
                            }
                        }
                        Text("开启后，两台 Mac 上的应用都可使用这里选中的麦克风。仅在应用打开共享输入时采集。")
                            .font(.caption).foregroundStyle(.secondary)
                        if audio.permissionDenied || (audio.allowsLocalMicrophone && !audio.report.microphoneAuthorized) {
                            Label("请在系统设置中允许 DeskBlend 使用麦克风。", systemImage: "lock.trianglebadge.exclamationmark")
                                .font(.callout).foregroundStyle(.orange)
                        }
                    }
                    if let problem {
                        Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    } else if audio.peerState(side) == .failed {
                        Label("请在 \(peer) 检查音频设备和录制权限。", systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange)
                    }
                }
            }
        }
    }

    private func deviceText(_ device: AudioDevice) -> String {
        let owner = device.owner == model.links.localPin ? "本机" : peer
        return device.name + " · " + owner
    }

    private func picker(_ side: AudioSide, primary: Bool) -> some View {
        let preference = audio.policy(side)
        let current = primary ? preference.primary : preference.backup
        let choices = audio.devices(side)
        let title = primary ? "首选" : "次选"
        let automatic = primary ? "自动优先 AirPods Pro" : "自动选择内置设备"
        return VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Picker(title, selection: Binding(get: { current?.id ?? "" }, set: { id in
                let device = choices.first { $0.id == id }
                audio.select(side, primary: primary ? device : preference.primary,
                             backup: primary ? preference.backup : device)
            })) {
                Text(automatic).tag("")
                if let current, !choices.contains(where: { $0.id == current.id }) {
                    Text(deviceText(current) + "（离线）").tag(current.id).disabled(true)
                }
                ForEach(choices) { device in
                    Text(deviceText(device)).tag(device.id)
                        .disabled(!primary && device.id == preference.primary?.id)
                }
            }.labelsHidden().lineLimit(1).truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func detail(_ side: AudioSide) -> String {
        if !audio.enabled(side) {
            return side == .output ? "用一副耳机或一组扬声器同时听两台 Mac 的声音。" : "在两台 Mac 上使用同一个耳麦或内置麦克风。"
        }
        if let device = audio.selected(side) { return deviceText(device) }
        if !audio.peerEnabled(side) { return "请在 \(peer) 也开启这个开关。" }
        if side == .input && audio.devices(.input).isEmpty { return "请在提供输入的 Mac 上允许使用本机麦克风。" }
        return "首选和次选都不可用，请连接设备或重新选择。"
    }

    private func status(_ side: AudioSide) -> String {
        guard model.links.supportsAudio && !audio.suspended else { return "已暂停" }
        guard audio.peerEnabled(side) else { return "等待对端" }
        if audio.peerState(side) == .failed { return "对端异常" }
        if side == .input {
            if audio.muted { return "已静音" }
            if audio.peerMuted { return "对端已静音" }
            if audio.report.inputProblem != nil { return "需检查" }
            guard audio.selected(side) != nil else { return "等待设备" }
            if audio.report.recording || audio.peerState(side) == .active { return "使用中" }
            return audio.report.published ? (audio.report.reading ? "正在连接" : "等待应用") : "准备中"
        }
        if audio.report.outputProblem != nil { return "需检查" }
        guard audio.selected(side) != nil else { return "等待设备" }
        if audio.output.retrying { return "正在重连" }
        let active = audio.report.capturing != nil || audio.peerState(side) == .active
        return audio.output.connected && active ? "共享中" : "正在连接"
    }

    private func tint(_ side: AudioSide) -> Color {
        switch status(side) {
        case "使用中", "共享中": Theme.teal
        case "需检查", "对端异常", "已静音", "对端已静音": .orange
        default: .secondary
        }
    }

    private func changeGrant(_ desired: Bool) {
        if !desired { audio.allowLocalMicrophone(false); return }
        audio.requestMicrophone { await AVCaptureDevice.requestAccess(for: .audio) }
    }

    private func openPrivacy(_ pane: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
            NSWorkspace.shared.open(url)
        }
    }
}
