import SwiftUI
import AssistantCore

struct AISettingsView: View {
    @AppStorage(DefaultsKey.ompPath) private var ompPath = ""
    @AppStorage(DefaultsKey.apiBaseURL) private var baseURL = APIConfig.defaultBaseURL.absoluteString
    @AppStorage(DefaultsKey.apiModel) private var apiModel = APIConfig.knownModels[0]
    @AppStorage(DefaultsKey.apiUseOpenAIKey) private var useOpenAIKey = true
    @AppStorage(DefaultsKey.agentMode) private var mode = ""
    @State private var testResult: String?
    @State private var testing = false

    var body: some View {
        Form {
            Section {
                Picker("Before acting", selection: Binding(get: { ApprovalMode(rawValue: mode) ?? .askEach }, set: { AgentSettings.setMode($0) })) {
                    ForEach(ApprovalMode.allCases) { Label($0.displayName, systemImage: $0.symbol).tag($0) }
                }
            } header: {
                Text("Approvals")
            } footer: {
                Text((ApprovalMode(rawValue: mode) ?? .askEach).explanation + (mode == ApprovalMode.guided.rawValue ? String(localized: " Edit them from the button under the message field.") : ""))
            }

            Section {
                LabeledContent("OMP") {
                    if let url = AgentSettings.ompURL {
                        Text((url.path as NSString).abbreviatingWithTildeInPath).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    } else {
                        Text("Not found").foregroundStyle(.orange)
                    }
                }
                TextField("Custom location", text: $ompPath, prompt: Text("Optional"))
            } header: {
                Text("Assistant")
            } footer: {
                Text("The assistant runs on OMP and uses the login you already have there. Keys below are given to OMP only while it runs.")
            }

            Section {
                ForEach(KeychainStore.Account.allCases.filter { $0.environmentName != nil }) { KeyRow(account: $0) }
            } header: {
                Text("Provider Keys")
            } footer: {
                Text("Stored in the macOS Keychain.")
            }

            Section {
                TextField("Address", text: $baseURL)
                Picker("Model", selection: $apiModel) {
                    ForEach(modelChoices, id: \.self) { Text($0).tag($0) }
                }
                Toggle("Use the OpenAI key", isOn: $useOpenAIKey)
                if !useOpenAIKey { KeyRow(account: .transcription) }
                HStack {
                    Button("Test Connection") { test() }.disabled(testing)
                    if testing { ProgressView().controlSize(.small) }
                    if let testResult { Text(testResult).font(.caption).foregroundStyle(.secondary) }
                }
            } header: {
                Text("Cloud Transcription")
            } footer: {
                Text("Works with OpenAI and any server that offers the same /audio/transcriptions endpoint. Audio is uploaded to that address. DeepSeek and Claude do not transcribe audio.")
            }
        }
        .formStyle(.grouped)
    }

    private var modelChoices: [String] {
        APIConfig.knownModels.contains(apiModel) ? APIConfig.knownModels : [apiModel] + APIConfig.knownModels
    }

    private func test() {
        guard let config = TranscriptionSettings.apiConfig() else {
            testResult = String(localized: "Add a key first.")
            return
        }
        testing = true
        testResult = nil
        Task {
            defer { testing = false }
            var request = URLRequest(url: config.baseURL.appendingPathComponent("models"))
            request.timeoutInterval = 15
            request.setValue("Bearer \(config.apiKey)", forHTTPHeaderField: "Authorization")
            guard config.baseURL.scheme == "https" || ["localhost", "127.0.0.1"].contains(config.baseURL.host ?? "") else {
                testResult = String(localized: "The address must use https.")
                return
            }
            do {
                let (_, response) = try await URLSession.shared.data(for: request)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                testResult = (200..<300).contains(status) ? String(localized: "Connected") : (status == 401 ? String(localized: "The key was refused") : "HTTP \(status)")
            } catch {
                testResult = error.localizedDescription
            }
        }
    }
}

private struct KeyRow: View {
    let account: KeychainStore.Account
    @State private var input = ""
    @State private var saved: Bool

    init(account: KeychainStore.Account) {
        self.account = account
        _saved = State(initialValue: KeychainStore.has(account))
    }

    var body: some View {
        LabeledContent(account.title) {
            if saved {
                HStack(spacing: 10) {
                    Label("Saved", systemImage: "checkmark.circle.fill").foregroundStyle(.green).font(.callout)
                    Button("Remove") { KeychainStore.delete(account); saved = false }
                }
            } else {
                HStack {
                    SecureField("API key", text: $input).frame(minWidth: 180)
                    Button("Save") {
                        if KeychainStore.save(input, for: account) { saved = true; input = "" }
                    }
                    .disabled(input.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
    }
}
