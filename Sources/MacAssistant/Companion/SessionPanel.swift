import AppKit
import SwiftUI
import AssistantCore

/// The assistant's presence while a voice session is open: the orb, what it is saying, and one bubble for each task it is working on.
/// It floats at the top right, never takes focus, and only covers the space its bubbles need.
@MainActor
final class SessionPanelController {
    private var panel: NSPanel?
    private var host: NSHostingView<SessionPanelView>?
    private let voice: VoiceController
    private let tasks: TaskCenter

    init(voice: VoiceController, tasks: TaskCenter) {
        self.voice = voice
        self.tasks = tasks
    }

    /// Called several times a second with the companion's timer.
    func update() {
        // Passive listening for the wake phrase shows nothing: the panel appears when the assistant is actually attending to you.
        let visible = voice.isSessionOpen || voice.state == .speaking || tasks.conductor.isBusy || !tasks.bubbles.isEmpty
        guard visible else { return hide() }
        let panel = self.panel ?? make()
        self.panel = panel
        place(panel)
        if !panel.isVisible {
            panel.alphaValue = 0
            panel.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { $0.duration = 0.25; panel.animator().alphaValue = 1 }
        }
    }

    private func place(_ panel: NSPanel) {
        guard let host, let screen = NSScreen.main else { return }
        let size = host.fittingSize
        guard size.width > 0, size.height > 0 else { return }
        let origin = NSPoint(x: screen.visibleFrame.maxX - size.width - 14, y: screen.visibleFrame.maxY - size.height - 8)
        let frame = NSRect(origin: origin, size: size)
        if panel.frame != frame { panel.setFrame(frame, display: true) }
    }

    private func hide() {
        guard let panel, panel.isVisible else { return }
        NSAnimationContext.runAnimationGroup({ $0.duration = 0.35; panel.animator().alphaValue = 0 }, completionHandler: { panel.orderOut(nil) })
    }

    private func make() -> NSPanel {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 340, height: 80), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .statusBar
        panel.hidesOnDeactivate = false   // it matters most while another app is in front
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        let host = NSHostingView(rootView: SessionPanelView(voice: voice, tasks: tasks))
        host.sizingOptions = [.intrinsicContentSize]
        panel.contentView = host
        self.host = host
        return panel
    }
}

struct SessionPanelView: View {
    let voice: VoiceController
    let tasks: TaskCenter

    var body: some View {
        // Re-read the clock every second, so "Ready" goes away when the session times out.
        TimelineView(.periodic(from: .now, by: 1)) { _ in content }
    }

    private var content: some View {
        VStack(alignment: .trailing, spacing: 8) {
            PresenceOrb(voice: voice, thinking: tasks.conductor.isBusy, ready: voice.isSessionOpen)
                .frame(height: 56)
            if let caption = voice.caption {
                CaptionBubble(text: caption.text, isAssistant: caption.isAssistant)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                VStack(alignment: .trailing, spacing: 8) {
                    ForEach(tasks.bubbles) { task in
                        TaskBubble(task: task)
                            .transition(.asymmetric(insertion: .scale(scale: 0.9, anchor: .topTrailing).combined(with: .opacity), removal: .opacity))
                    }
                }
            }
        }
        .frame(width: 340, alignment: .trailing)
        .padding(.bottom, 4)
        .animation(.spring(duration: 0.4, bounce: 0.18), value: tasks.bubbles.map(\.number))
        .animation(.smooth(duration: 0.3), value: voice.caption?.text)
    }
}

/// What was just heard or said, as a soft subtitle.
struct CaptionBubble: View {
    let text: String
    let isAssistant: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: isAssistant ? "waveform" : "mic.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(isAssistant ? Color.purple : Color.cyan)
                .padding(.top, 2)
            Text(text)
                .font(.system(size: 13, weight: .regular, design: .rounded))
                .foregroundStyle(isAssistant ? .primary : .secondary)
                .fixedSize(horizontal: false, vertical: true)
                .multilineTextAlignment(.leading)
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(.white.opacity(0.12), lineWidth: 0.5))
        .frame(maxWidth: 300, alignment: .trailing)
    }
}

/// One task: its own small orb, what it is doing right now, how far along, and the controls that matter.
struct TaskBubble: View {
    let task: VoiceTask
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var palette: [Color] {
        switch task.number % 4 {
        case 1: [.purple, .indigo, .blue]
        case 2: [.orange, .pink, .purple]
        case 3: [.mint, .teal, .cyan]
        default: [.yellow, .orange, .red]
        }
    }

    var body: some View {
        let state = task.state
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 12) {
                TaskOrb(colors: palette, state: state, animated: !reduceMotion)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(task.displayTitle)
                            .font(.system(size: 13, weight: .semibold, design: .rounded))
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 4)
                        Text(task.elapsedLabel)
                            .font(.system(size: 11, weight: .regular, design: .rounded).monospacedDigit())
                            .foregroundStyle(.tertiary)
                    }
                    Text(task.line)
                        .font(.system(size: 12, weight: .regular, design: .rounded))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .contentTransition(.opacity)
                }
                Group {
                    if task.isRunning || task.isQueued {
                        Button { task.stop() } label: { Image(systemName: "stop.circle.fill").font(.system(size: 16)).foregroundStyle(.tertiary) }
                            .help(task.isQueued ? String(localized: "Remove from the queue") : String(localized: "Stop this task"))
                    } else {
                        if task.canContinue {
                            Button { AppModel.companion.tasks.resume(task) } label: { Image(systemName: "play.circle.fill").font(.system(size: 16)).foregroundStyle(.tint) }
                                .help("Continue this task")
                        }
                        Button { task.dismissed = true } label: { Image(systemName: "xmark.circle.fill").font(.system(size: 16)).foregroundStyle(.tertiary) }
                            .help("Dismiss")
                    }
                }
                .buttonStyle(.plain)
            }
            if let progress = task.progress, progress.total > 1, task.isRunning {
                ProgressDots(done: progress.done, total: progress.total, tint: palette[0])
            }
            if let entry = task.session.pendingApprovals.first {
                ApprovalRow(entry: entry)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
        .frame(width: 320, alignment: .leading)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(.white.opacity(0.14), lineWidth: 0.5))
        .overlay(alignment: .leading) {
            Capsule().fill(palette[0].gradient).frame(width: 3).padding(.vertical, 14).opacity(task.isRunning ? 0.9 : 0.35)
        }
        .animation(.smooth(duration: 0.3), value: task.line)
        .animation(.smooth(duration: 0.3), value: state)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Task \(task.number), \(task.title). \(task.line)")
    }
}

/// A small living orb for a task. It swirls while the task works, turns into a check when it is done.
struct TaskOrb: View {
    let colors: [Color]
    let state: String
    let animated: Bool

    var body: some View {
        TimelineView(.animation(paused: !animated || state != "running")) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            ZStack {
                ForEach(0..<3, id: \.self) { i in
                    let phase = t * (0.9 + Double(i) * 0.35) + Double(i) * 2.1
                    Ellipse()
                        .fill(colors[i].gradient)
                        .frame(width: 20, height: 16)
                        .offset(x: animated ? cos(phase) * 3 : 0, y: animated ? sin(phase) * 3 : 0)
                        .blendMode(.plusLighter)
                }
            }
            .frame(width: 30, height: 30)
            .blur(radius: 3)
            .clipShape(Circle())
            .saturation(state == "running" || state == "waiting_for_approval" ? 1 : 0.35)
            .overlay(Circle().strokeBorder(.white.opacity(0.25), lineWidth: 0.5))
            .overlay {
                switch state {
                case "finished": Image(systemName: "checkmark").font(.system(size: 13, weight: .bold)).foregroundStyle(.white)
                case "failed": Image(systemName: "exclamationmark").font(.system(size: 13, weight: .bold)).foregroundStyle(.white)
                case "stopped": Image(systemName: "stop.fill").font(.system(size: 10)).foregroundStyle(.white)
                case "waiting_for_approval": Image(systemName: "hand.raised.fill").font(.system(size: 11)).foregroundStyle(.white)
                default: EmptyView()
                }
            }
        }
        .frame(width: 30, height: 30)
    }
}

struct ProgressDots: View {
    let done: Int
    let total: Int
    let tint: Color

    var body: some View {
        HStack(spacing: 3) {
            ForEach(0..<min(total, 12), id: \.self) { i in
                Capsule().fill(i < done ? AnyShapeStyle(tint.gradient) : AnyShapeStyle(.quaternary)).frame(height: 3)
            }
        }
        .padding(.leading, 42)
    }
}

/// An approval a task is waiting on, answerable by tapping or by saying yes or no. High-risk actions can only be denied here.
struct ApprovalRow: View {
    let entry: AgentEntry

    private var risky: Bool { entry.call.map { ApprovalPolicy.risk(of: $0) == .high } ?? false }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(entry.text)
                .font(.system(size: 12, weight: .medium, design: .rounded))
                .lineLimit(6).fixedSize(horizontal: false, vertical: true)
            if let reason = entry.status {
                Text(reason).font(.caption).foregroundStyle(risky ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary)).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                if risky {
                    Button("Allow") { AppModel.respond(toPermission: entry.id, allow: true) }.buttonStyle(.bordered)
                } else {
                    Button("Allow") { AppModel.respond(toPermission: entry.id, allow: true) }.buttonStyle(.borderedProminent)
                }
                Button("Deny") { AppModel.respond(toPermission: entry.id, allow: false) }
                    .buttonStyle(.bordered)
            }
            .controlSize(.small)
            StopAskingButton(entry: entry)
        }
        .padding(10)
        .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}
