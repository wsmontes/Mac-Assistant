import AppKit
import Carbon.HIToolbox
import AssistantCore
import SwiftUI

/// A system-wide shortcut that works from any app, without extra permissions.
final class GlobalHotKey {
    private var hotKeyRef: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?
    private let callback: () -> Void

    init?(keyCode: Int, modifiers: Int, callback: @escaping () -> Void) {
        self.callback = callback
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let context = Unmanaged.passUnretained(self).toOpaque()
        let installed = InstallEventHandler(GetApplicationEventTarget(), { _, _, userData in
            guard let userData else { return noErr }
            Unmanaged<GlobalHotKey>.fromOpaque(userData).takeUnretainedValue().callback()
            return noErr
        }, 1, &spec, context, &handlerRef)
        guard installed == noErr else { return nil }
        let id = EventHotKeyID(signature: OSType(0x4D414153), id: 1)
        guard RegisterEventHotKey(UInt32(keyCode), UInt32(modifiers), id, GetApplicationEventTarget(), 0, &hotKeyRef) == noErr else { return nil }
    }

    deinit {
        if let hotKeyRef { UnregisterEventHotKey(hotKeyRef) }
        if let handlerRef { RemoveEventHandler(handlerRef) }
    }
}

private final class QuickPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class QuickPanelController {
    static let shared = QuickPanelController()
    private var panel: QuickPanel?
    private var hotKey: GlobalHotKey?
    private let width: CGFloat = 640

    var isEnabled = false {
        didSet {
            guard isEnabled != oldValue else { return }
            if isEnabled {
                hotKey = GlobalHotKey(keyCode: kVK_Space, modifiers: optionKey) { [weak self] in
                    DispatchQueue.main.async { MainActor.assumeIsolated { self?.toggle() } }
                }
            } else {
                hotKey = nil
                hide()
            }
        }
    }

    func toggle() { panel?.isVisible == true ? hide() : show() }

    func hide() { panel?.orderOut(nil) }

    /// - Parameter focus: false shows the panel without taking the keyboard, for things that must be seen but
    ///   must not interrupt what you are typing.
    func show(focus: Bool = true) {
        let panel = self.panel ?? makePanel()
        self.panel = panel
        position(panel, height: panel.frame.height)
        if focus { panel.makeKeyAndOrderFront(nil) } else { panel.orderFrontRegardless() }
        NotificationCenter.default.post(name: .quickPanelDidShow, object: nil)
    }

    private func makePanel() -> QuickPanel {
        let panel = QuickPanel(contentRect: NSRect(x: 0, y: 0, width: width, height: 76),
                               styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView], backing: .buffered, defer: false)
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false   // these panels matter most while another app is in front
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovableByWindowBackground = true
        panel.isReleasedWhenClosed = false
        let root = QuickPanelView(
            close: { [weak self] in self?.hide() },
            openMain: { [weak self] in
                self?.hide()
                AppModel.navigation.selection = .assistant
                AppModel.navigation.windowRequest += 1
            },
            resize: { [weak self] height in self?.resize(to: height) }
        )
        .environment(AppModel.agent).environment(AppModel.composer)
        panel.contentView = NSHostingView(rootView: root)
        return panel
    }

    private func resize(to height: CGFloat) {
        guard let panel, abs(panel.frame.height - height) > 1 else { return }
        let top = panel.frame.maxY
        panel.setFrame(NSRect(x: panel.frame.minX, y: top - height, width: width, height: height), display: true)
    }

    private func position(_ panel: NSPanel, height: CGFloat) {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main
        guard let area = screen?.visibleFrame else { return }
        let x = area.midX - width / 2
        let top = area.maxY - area.height * 0.2
        panel.setFrame(NSRect(x: x, y: top - height, width: width, height: height), display: true)
    }
}

extension Notification.Name {
    static let quickPanelDidShow = Notification.Name("quickPanelDidShow")
}

private struct HeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 76
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

struct QuickPanelView: View {
    let close: () -> Void
    let openMain: () -> Void
    let resize: (CGFloat) -> Void
    @Environment(AgentSession.self) private var agent
    @Environment(Composer.self) private var composer
    @State private var startIndex = 0
    @FocusState private var focused: Bool

    private var recent: [AgentEntry] { Array(agent.entries.dropFirst(startIndex)) }
    private var answer: String? { recent.last { $0.kind == .assistant }?.text }
    private var approvals: [AgentEntry] { recent.filter { $0.kind == .permission && $0.resolution == .pending } }
    private var steps: Int { recent.filter { $0.kind == .tool }.count }

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 6) {
            AttachmentChips().padding(.horizontal, 18).padding(.top, composer.attachments.isEmpty ? 0 : 10)
            HStack(spacing: 12) {
                Image(systemName: agent.isBusy ? "ellipsis" : "sparkles").font(.title3).foregroundStyle(.tint)
                    .symbolEffect(.variableColor.iterative, isActive: agent.isBusy).frame(width: 24)
                TextField("Ask Mac Assistant…", text: Bindable(composer).text)
                    .textFieldStyle(.plain).font(.title3).focused($focused)
                    .onSubmit(send)
                if agent.isBusy {
                    Button { agent.cancel() } label: { Image(systemName: "stop.circle.fill").font(.title3) }.buttonStyle(.borderless).help("Stop")
                }
            }
            .padding(.horizontal, 18).frame(minHeight: 62)
            }

            if answer != nil || !approvals.isEmpty || steps > 0 {
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(approvals) { entry in approvalRow(entry) }
                        if steps > 0 && answer == nil { Text("Working… \(steps) step\(steps == 1 ? "" : "s")").font(.callout).foregroundStyle(.secondary) }
                        if let answer { Text(markdown(answer)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                    }
                    .padding(18)
                }
                .frame(maxHeight: 340)
                Divider()
                HStack {
                    Text("esc to close").font(.caption).foregroundStyle(.tertiary)
                    Spacer()
                    Button("Open in Assistant", action: openMain).buttonStyle(.borderless).font(.caption)
                }
                .padding(.horizontal, 18).padding(.vertical, 8)
            }
        }
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(.primary.opacity(0.08)))
        .background(GeometryReader { Color.clear.preference(key: HeightKey.self, value: $0.size.height) })
        .onPreferenceChange(HeightKey.self) { resize($0) }
        .onExitCommand(perform: close)
        .onAppear { focus() }
        .onReceive(NotificationCenter.default.publisher(for: .quickPanelDidShow)) { _ in
            if !agent.isBusy { startIndex = agent.entries.count }
            focus()
        }
    }

    private func approvalRow(_ entry: AgentEntry) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Approval needed", systemImage: "hand.raised.fill").font(.caption.weight(.semibold)).foregroundStyle(.orange)
            Text(entry.text).font(.callout.monospaced()).lineLimit(4)
            HStack {
                ForEach(entry.options.filter { $0.kind == "allow_once" || $0.kind == "reject_once" }) { option in
                    Button(option.kind == "allow_once" ? "Allow" : "Deny") { agent.answer(entry, option: option) }
                        .buttonStyle(.bordered).tint(option.kind == "reject_once" ? .red : nil).controlSize(.small)
                        .accessibilityLabel(option.kind == "allow_once" ? "Allow" : "Deny")
                        .accessibilityHint(entry.text)
                }
            }
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func focus() { DispatchQueue.main.async { focused = true } }

    private func send() {
        guard composer.canSend, !agent.isBusy else { return }
        startIndex = agent.entries.count
        composer.send(to: agent)
    }

    private func markdown(_ text: String) -> AttributedString {
        (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(text)
    }
}
