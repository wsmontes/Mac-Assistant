import AppKit
import SwiftUI
import AssistantCore

/// A small living orb at the top of the screen while the assistant hears, thinks or speaks. It never takes focus
/// and ignores clicks, so it is felt rather than used.
@MainActor
final class PresenceOrbController {
    private var panel: NSPanel?
    private let voice: VoiceController
    private let agent: AgentSession

    init(voice: VoiceController, agent: AgentSession) {
        self.voice = voice
        self.agent = agent
    }

    /// Called on every companion tick and state change.
    func update() {
        let visible = [.hearing, .transcribing, .speaking].contains(voice.state) || (voice.isListening && agent.isBusy)
        if visible { show() } else { hide() }
    }

    private func show() {
        let panel = self.panel ?? make()
        self.panel = panel
        guard !panel.isVisible else { return }
        if let screen = NSScreen.main {
            let size = panel.frame.size
            panel.setFrameOrigin(NSPoint(x: screen.frame.midX - size.width / 2, y: screen.visibleFrame.maxY - size.height - 6))
        }
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { $0.duration = 0.25; panel.animator().alphaValue = 1 }
    }

    private func hide() {
        guard let panel, panel.isVisible else { return }
        NSAnimationContext.runAnimationGroup({ $0.duration = 0.35; panel.animator().alphaValue = 0 }, completionHandler: { panel.orderOut(nil) })
    }

    private func make() -> NSPanel {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 160, height: 56), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .statusBar
        panel.hidesOnDeactivate = false   // these panels matter most while another app is in front
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.contentView = NSHostingView(rootView: PresenceOrb(voice: voice, agent: agent))
        return panel
    }
}

struct PresenceOrb: View {
    let voice: VoiceController
    let agent: AgentSession
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var colors: [Color] {
        switch voice.state {
        case .hearing: [.cyan, .blue, .mint]
        case .speaking: [.orange, .pink, .purple]
        default: [.purple, .indigo, .blue]
        }
    }

    private var label: String {
        switch voice.state {
        case .hearing: "Listening"
        case .transcribing: "Understanding"
        case .speaking: "Speaking"
        default: agent.isBusy ? "Thinking" : ""
        }
    }

    var body: some View {
        TimelineView(.animation(paused: reduceMotion)) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            let level = Double(voice.level)
            let breath = reduceMotion ? 0 : sin(t * 2.2) * 0.06
            HStack(spacing: 10) {
                ZStack {
                    ForEach(0..<3, id: \.self) { i in
                        let phase = t * (0.9 + Double(i) * 0.35) + Double(i) * 2.1
                        Ellipse()
                            .fill(colors[i].gradient)
                            .frame(width: 22 + level * 10, height: 18 + level * 12)
                            .offset(x: reduceMotion ? 0 : cos(phase) * (3 + level * 4), y: reduceMotion ? 0 : sin(phase) * (3 + level * 4))
                            .blendMode(.plusLighter)
                    }
                }
                .frame(width: 34, height: 34)
                .blur(radius: 3.5)
                .scaleEffect(1 + breath + level * 0.25)
                .clipShape(Circle())
                .overlay(Circle().strokeBorder(.white.opacity(0.25), lineWidth: 0.5))
                Text(label)
                    .font(.system(size: 12, weight: .medium, design: .rounded))
                    .foregroundStyle(.primary)
                    .contentTransition(.opacity)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(.white.opacity(0.12), lineWidth: 0.5))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .animation(.smooth(duration: 0.3), value: label)
        }
        .accessibilityElement()
        .accessibilityLabel("Mac Assistant: \(label)")
    }
}
