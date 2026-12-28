import AppKit
import SwiftUI

enum Theme {
    static let blue = Color(red: 0.04, green: 0.43, blue: 0.91)
    static let teal = Color(red: 0.06, green: 0.64, blue: 0.58)
    static let line = Color.primary.opacity(0.085)
    static let panel = Color(nsColor: .controlBackgroundColor)
    static let background = Color(nsColor: .windowBackgroundColor)
}

struct Panel<Content: View>: View {
    var padding: CGFloat = 18
    @ViewBuilder var content: () -> Content
    var body: some View {
        content()
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.panel, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Theme.line, lineWidth: 1))
    }
}

struct Badge: View {
    let title: String
    var tint: Color = .secondary
    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(tint).frame(width: 7, height: 7)
            Text(title).font(.system(size: 12, weight: .medium)).lineLimit(1)
        }
        .padding(.vertical, 5).padding(.horizontal, 10)
        .background(tint.opacity(0.10), in: Capsule())
    }
}

struct LabeledRow<Content: View>: View {
    let icon: String
    let title: String
    var detail: String?
    var tint: Color = Theme.blue
    @ViewBuilder var content: () -> Content
    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon).font(.system(size: 16, weight: .medium))
                .foregroundStyle(tint).frame(width: 32, height: 32)
                .background(tint.opacity(0.105), in: RoundedRectangle(cornerRadius: 9))
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.system(size: 14, weight: .medium))
                if let detail { Text(detail).font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            }.layoutPriority(1)
            Spacer(minLength: 8)
            content().fixedSize()
        }
    }
}

struct SidebarMaterial: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .sidebar
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }
    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

struct RootView: View {
    @Bindable var model: AppModel
    @ViewState private var hovering: Page?
    @Environment(\.colorScheme) private var scheme
    private var contentTitle: String { model.page.rawValue }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
                .frame(width: 196)
                .background(SidebarMaterial())
            Rectangle().fill(Theme.line).frame(width: 1)
            VStack(spacing: 0) {
                HStack(alignment: .center) {
                    Text(contentTitle).font(.system(size: 25, weight: .bold))
                    Spacer()
                    SharingControl(model: model)
                }
                .padding(.horizontal, 28).padding(.bottom, 18).padding(.top, 41)
                ScrollView {
                    VStack(alignment: .leading, spacing: 15) {
                        if let text = model.notice ?? model.links.error {
                            HStack(spacing: 10) {
                                Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange)
                                Text(text).font(.callout).fixedSize(horizontal: false, vertical: true)
                                Spacer()
                                Button { model.notice = nil; model.links.error = nil } label: {
                                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                                }.buttonStyle(.plain).help("关闭提示")
                            }
                            .padding(12).background(.orange.opacity(0.09), in: RoundedRectangle(cornerRadius: 12))
                        }
                        switch model.page {
                        case .connection: ConnectionPanel(model: model)
                        case .layout: LayoutEditor(model: model)
                        case .colorSync: ColorSyncPanel(model: model)
                        case .input: InputPanel(model: model)
                        case .exchange: SharingPanel(model: model)
                        case .audio: AudioPanel(model: model)
                        case .access: AccessPanel(model: model)
                        case .permissions: PermissionsPanel(model: model)
                        }
                    }
                    .padding(.horizontal, 28).padding(.bottom, 26)
                }
                .scrollBounceBehavior(.basedOnSize)
                .id(model.page)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Theme.background)
        }
        .font(.system(size: 13))
        .frame(minWidth: 838, minHeight: 622)
        .disabled(model.reopening)
        .ignoresSafeArea()
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 7) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 41, height: 41)
                Text("DeskBlend").font(.system(size: 17, weight: .semibold, design: .rounded))
            }
            .padding(.leading, 5).padding(.bottom, 29).padding(.top, 47)
            ForEach(Page.allCases, id: \.self) { item in
                let selected = model.page == item
                Button {
                    model.page = item
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: item == .exchange && model.exchange.transferringFiles ?
                              "arrow.up.arrow.down" : item.icon)
                            .font(.system(size: 15, weight: .medium)).frame(width: 21)
                            .foregroundStyle(selected ? Color.white : Theme.blue)
                        Text(item.rawValue).font(.system(size: 14, weight: selected ? .semibold : .regular)).lineLimit(1)
                        Spacer()
                        if item == .connection && (model.cable != nil || model.links.confirmation != nil) {
                            Circle().fill(selected ? .white : .orange).frame(width: 7)
                        }
                    }
                    .padding(.horizontal, 11).frame(height: 38)
                    .foregroundStyle(selected ? Color.white : Color.primary)
                    .background(selected ? Theme.blue : Color.primary.opacity(hovering == item ? 0.06 : 0),
                                in: RoundedRectangle(cornerRadius: 10))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { hovering = $0 ? item : nil }
                .padding(.bottom, 4)
            }
            Spacer()
            SharingHint(model: model)
            Divider().padding(.horizontal, 6)
            HStack(spacing: 9) {
                Image(systemName: "laptopcomputer").font(.system(size: 20)).foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 3) {
                    Text(model.links.name).lineLimit(1).truncationMode(.middle).font(.system(size: 13, weight: .medium))
                    Text("本机 · \(model.desk.screens.count) 块屏幕").font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 7).padding(.top, 18).padding(.bottom, 24)
        }
        .padding(.horizontal, 13)
        .frame(maxHeight: .infinity)
        .background(Theme.blue.opacity(scheme == .dark ? 0.04 : 0.018))
    }
}

private struct SharingControl: View {
    let model: AppModel

    var body: some View {
        if model.desk.session.role != .local || model.probeIntercept {
            Button("停止共享") { model.stopAllSharing() }
                .buttonStyle(.borderedProminent).tint(.red)
        } else {
            Badge(title: model.serviceTitle,
                  tint: model.links.online != nil ? Theme.teal : (model.running ? Theme.blue : .secondary))
        }
    }
}

private struct SharingHint: View {
    let model: AppModel

    var body: some View {
        if model.sharing {
            VStack(alignment: .leading, spacing: 7) {
                Label(model.sessionTitle, systemImage: "cursorarrow.motionlines")
                    .font(.system(size: 12, weight: .medium)).foregroundStyle(Theme.teal)
                Text(model.desk.session.localCapture ? "⌃ ⌥ Esc   停止共享" : "从菜单栏停止共享")
                    .font(.caption).foregroundStyle(.secondary)
            }.padding(.leading, 10).padding(.bottom, 17)
        }
    }
}

// Command Line Tools 27.3 ships the State property wrapper but not the
// same-named external SwiftUIMacros plugin. Select the public wrapper by type.
typealias ViewState<Value> = SwiftUI.State<Value>
