import AppKit
import SwiftUI
import AssistantCore

/// The orb and its one-word state. It sits at the top of the session panel.
struct PresenceOrb: View {
    let voice: VoiceController
    /// The conductor is working out an answer.
    let thinking: Bool
    /// A session is open and nothing is happening: the assistant is waiting for you.
    let ready: Bool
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
        case .hearing: ready ? String(localized: "Listening") : ""
        case .transcribing: ready ? String(localized: "Understanding") : ""
        case .speaking: String(localized: "Speaking")
        default: thinking ? String(localized: "Thinking") : (ready ? String(localized: "Ready") : "")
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
