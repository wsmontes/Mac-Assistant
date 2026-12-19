import AssistantCore
import SwiftUI

extension ApprovalMode {
    var symbol: String {
        switch self {
        case .askEach: "hand.raised"
        case .trusted: "checkmark.shield"
        case .guided: "checklist"
        case .free: "bolt"
        case .unsupervised: "infinity"
        }
    }

    var explanation: String {
        switch self {
        case .askEach: String(localized: "Every step that changes something waits for you.")
        case .trusted: String(localized: "It works on its own and stops only to delete, send, publish, pay, or touch the system and passwords.")
        case .guided: String(localized: "Your own rules decide what it may do.")
        case .free: String(localized: "Nothing asks, not even before deleting. It is only told to warn you.")
        case .unsupervised: String(localized: "Does everything without you, also in routines and while you’re away. It finishes long jobs by itself and tells you what it did.")
        }
    }
}

/// The one question that decides how often the assistant interrupts. Asked on first use, and until it is answered.
struct FreedomQuestion: View {
    @AppStorage(DefaultsKey.agentMode) private var mode = ""
    /// In the setup window the answer stays visible and can be changed. Elsewhere the question goes away once answered.
    var keepsAnswer = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                IconTile(symbol: "checkmark.shield", size: 34, tint: mode.isEmpty ? .accentColor : .green)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Can I decide the ordinary steps on my own?").font(.body.weight(.medium))
                    Text("I would stop only for what is critical: deleting, sending, publishing, paying, or changing the system or passwords.")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(3)
                }
            }
            HStack(spacing: 8) {
                choice(String(localized: "Yes, Ask Only When Critical"), .trusted)
                choice(String(localized: "No, Ask Every Time"), .askEach)
            }
            if keepsAnswer {
                Text(ApprovalMode(rawValue: mode).map { String(localized: "Now: \($0.displayName). You can change this whenever you like.") }
                     ?? String(localized: "Until you answer, I ask before every step that changes something."))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(14).frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func choice(_ title: String, _ option: ApprovalMode) -> some View {
        let chosen = mode == option.rawValue
        let button = Button { AgentSettings.setMode(option) } label: {
            if chosen { Label(title, systemImage: "checkmark") } else { Text(title) }
        }
        if chosen || (mode.isEmpty && option == .trusted) { button.buttonStyle(.borderedProminent) } else { button.buttonStyle(.bordered) }
    }
}

/// On every approval card for an ordinary step, so the way out is where the interruption is.
struct StopAskingButton: View {
    @AppStorage(DefaultsKey.agentMode) private var mode = ""
    let entry: AgentEntry

    private var applies: Bool {
        (mode.isEmpty || mode == ApprovalMode.askEach.rawValue) && entry.call.map { ApprovalPolicy.risk(of: $0) != .high } ?? false
    }

    var body: some View {
        if applies {
            Button("Allow, and Ask Only When Critical") { AgentSettings.setMode(.trusted) }
                .buttonStyle(.borderless).font(.caption)
                .help("Stops asking for ordinary steps. Deleting, sending, publishing, paying and system changes still ask. Change it in Settings > Assistant.")
        }
    }
}
