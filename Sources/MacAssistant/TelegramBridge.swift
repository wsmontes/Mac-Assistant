import AssistantCore
import SwiftUI

@MainActor
final class TelegramBridge: ObservableObject {
    static let shared = TelegramBridge()
    @Published private(set) var status = "Desativado"
    @Published private(set) var code: String?
    @Published private(set) var active = false
    private let defaults = UserDefaults.standard
    private var owner: Int64? {
        get { (defaults.object(forKey: "telegram.owner") as? NSNumber)?.int64Value }
        set { defaults.set(newValue, forKey: "telegram.owner") }
    }
    private var voiceTask: Task<Void, Never>?
    private let transcriber = LocalTranscriber()
    private var poll: Task<Void, Never>?
    private var outgoing: Task<Void, Never>?
    private var network = URLSession(configuration: .ephemeral)
    private var token = ""
    private var expires = Date()
    private let session = AgentSession(policy: AgentSettings.policy(), configProvider: AgentSettings.launchConfig)

    func resume() {
        guard owner != nil, !active else { return }
        guard let saved = KeychainStore.read(.telegram) else {
            status = "Token indisponível no Chaves do Mac."
            return
        }
        start(saved)
    }

    func pair(_ input: String) {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !active, value.range(of: #"^[0-9]+:[A-Za-z0-9_-]{20,}$"#, options: .regularExpression) != nil else {
            status = "Confira o token do BotFather."
            return
        }
        owner = nil
        guard KeychainStore.save(value, for: .telegram) else {
            status = "Não consegui salvar o token no Chaves."
            return
        }
        defaults.removeObject(forKey: "telegram.offset")
        code = String(UUID().uuidString.prefix(13)).replacingOccurrences(of: "-", with: "")
        expires = Date().addingTimeInterval(300)
        start(value)
    }

    func disconnect() {
        active = false
        voiceTask?.cancel()
        voiceTask = nil
        poll?.cancel()
        outgoing?.cancel()
        outgoing = nil
        network.invalidateAndCancel()
        session.newChat()
        owner = nil
        code = nil
        token = ""
        KeychainStore.delete(.telegram)
        status = "Desativado"
    }

    private func start(_ value: String) {
        token = value
        network = URLSession(configuration: .ephemeral)
        active = true
        status = "Conectando…"
        session.isBackground = true
        session.perceptionScopeID = "telegram"
        session.onSpend = { AppModel.usage.addSpend($0) }
        session.overSpendLimit = AppModel.agent.overSpendLimit
        session.onTurnFinished = { [weak self] answer in
            self?.reply(answer.isEmpty ? "A tarefa terminou sem resposta." : answer)
        }
        session.onNeedsAttention = { [weak self] entry in
            self?.requestApproval(entry)
        }
        poll = Task { await listen() }
    }

    private func requestApproval(_ entry: AgentEntry) {
        let id = entry.id.uuidString
        reply(["Autorizar uma vez?", entry.text, entry.status ?? "", "/permitir " + id, "/negar " + id]
            .filter { !$0.isEmpty }.joined(separator: "\n"))
    }

    private func handle(_ text: String) {
        if voiceTask != nil {
            switch text {
            case "/cancelar":
                voiceTask?.cancel()
                voiceTask = nil
                reply("Transcrição cancelada.")
            case "/status": reply("Transcrevendo o áudio…")
            default: reply("Ainda estou transcrevendo. Reenvie depois ou use /cancelar.")
            }
            return
        }
        let parts = text.split(separator: " ", maxSplits: 1)
        switch parts.first {
        case "/start", "/help":
            reply("Envie uma pergunta ou tarefa por texto ou áudio. /status · /cancelar · /nova")
        case "/nova":
            guard !session.isBusy else { reply("Use /cancelar primeiro."); return }
            session.newChat()
            reply("Nova conversa iniciada.")
        case "/status":
            if let pending = session.pendingApprovals.first { requestApproval(pending) }
            else { reply(session.isBusy ? "Trabalhando…" : "Disponível.") }
        case "/cancelar":
            guard session.isBusy else { reply("Nenhuma tarefa ativa."); return }
            session.cancel()
            reply("Cancelamento solicitado.")
        case "/permitir", "/negar":
            guard parts.count == 2, let id = UUID(uuidString: String(parts[1])),
                  let entry = session.pendingApprovals.first(where: { $0.id == id }) else {
                reply("Pedido inválido ou expirado. Consulte /status.")
                return
            }
            if parts.first == "/permitir" {
                guard let once = entry.options.first(where: { $0.kind == "allow_once" }) else {
                    reply("A ação não permite autorização única. Use /negar ou /cancelar.")
                    return
                }
                session.answer(entry, option: once)
            } else {
                session.answer(entry, option: entry.options.first { $0.kind == "reject_once" })
            }
            reply("Decisão registrada.")
        default:
            guard !text.hasPrefix("/") else { reply("Comando desconhecido. Use /help."); return }
            guard !session.isBusy else { reply("Ainda estou trabalhando. Reenvie depois ou use /cancelar."); return }
            guard !session.overSpendLimit() else { reply("Limite diário atingido."); return }
            session.policy = AgentSettings.policy()
            session.send(text)
        }
    }

    private struct Download: Decodable {
        struct File: Decodable { let file_path: String }
        let result: File
    }

    private func receive(_ audio: TelegramUpdate.Audio) {
        guard !session.isBusy, voiceTask == nil else {
            reply("Ainda estou trabalhando. Reenvie depois ou use /cancelar.")
            return
        }
        guard (audio.file_size ?? 0) <= 20 * 1024 * 1024 else {
            reply("Envie um áudio de até 20 MB.")
            return
        }
        voiceTask = Task {
            defer { if !Task.isCancelled { voiceTask = nil } }
            do {
                try Task.checkCancellation()
                let metadata = try await post("getFile", ["file_id": audio.file_id])
                try Task.checkCancellation()
                let path = try JSONDecoder().decode(Download.self, from: metadata).result.file_path
                guard let url = URL(string: "https://api.telegram.org/file/bot\(token)/\(path)") else {
                    throw URLError(.badURL)
                }
                let (bytes, response) = try await network.data(from: url)
                try Task.checkCancellation()
                guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
                guard bytes.count <= 20 * 1024 * 1024 else { throw TelegramAudio.Failure.tooLarge }
                let language = AppModel.companion.config.string("voice.language")
                let text = try await TelegramAudio.withWAV(bytes) { [transcriber] wav in
                    try await transcriber.transcribe(file: wav, language: language)
                }.trimmingCharacters(in: .whitespacesAndNewlines)
                try Task.checkCancellation()
                guard !text.isEmpty else { reply("Não entendi o áudio. Pode repetir?"); return }
                guard !text.hasPrefix("/") else { reply("Envie comandos com / por texto."); return }
                voiceTask = nil
                handle(text)
            } catch {
                guard !Task.isCancelled else { return }
                switch error {
                case TelegramAudio.Failure.missingDecoder: reply("Instale o FFmpeg no Mac para receber áudios.")
                case TelegramAudio.Failure.tooLarge: reply("Áudio muito grande. Envie em partes.")
                case is URLError: reply("Não consegui baixar o áudio do Telegram. Tente reenviar.")
                default: reply("Não consegui transcrever o áudio. Tente gravar novamente ou envie por texto.")
                }
            }
        }
    }

    private struct Updates: Decodable { let result: [TelegramUpdate] }

    private func listen() async {
        var offset = (defaults.object(forKey: "telegram.offset") as? NSNumber)?.int64Value ?? 0
        while !Task.isCancelled {
            if owner == nil && Date() >= expires {
                disconnect()
                status = "Código expirado. Inicie o pareamento novamente."
                return
            }
            do {
                let data = try await post("getUpdates", ["offset": offset, "timeout": 25, "allowed_updates": ["message"]])
                try Task.checkCancellation()
                let updates = try JSONDecoder().decode(Updates.self, from: data)
                for update in updates.result where update.update_id >= offset {
                    offset = update.update_id + 1
                    defaults.set(offset, forKey: "telegram.offset")
                    guard let message = update.incoming(owner: owner, code: Date() < expires ? code : nil) else { continue }
                    if owner == nil {
                        owner = message.id
                        code = nil
                        handle("/start")
                    } else if let audio = message.audio {
                        receive(audio)
                    } else { handle(message.text) }
                }
                status = owner.map { "Conectado à conta \($0)" } ?? "Aguardando pareamento…"
            } catch {
                guard !Task.isCancelled else { return }
                status = "Falha na conexão. Confira o token e se outro serviço usa o bot. Tentando novamente…"
                try? await Task.sleep(for: .seconds(8))
            }
        }
    }

    private func reply(_ text: String) {
        guard let owner, active else { return }
        let previous = outgoing
        outgoing = Task {
            await previous?.value
            do {
                for part in TelegramUpdate.chunks(text) {
                    try Task.checkCancellation()
                    _ = try await post("sendMessage", ["chat_id": owner, "text": part,
                        "link_preview_options": ["is_disabled": true]])
                    try await Task.sleep(for: .seconds(1))
                }
            } catch {
                if !Task.isCancelled { status = "Falha ao entregar a resposta." }
            }
        }
    }

    private func post(_ method: String, _ body: [String: Any]) async throws -> Data {
        guard let url = URL(string: "https://api.telegram.org/bot\(token)/\(method)") else { throw URLError(.badURL) }
        var request = URLRequest(url: url, timeoutInterval: 45)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await network.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return data
    }
}

struct TelegramSettingsView: View {
    @ObservedObject private var bridge = TelegramBridge.shared
    @State private var token = ""

    var body: some View {
        Form {
            Section("Telegram") {
                Text(verbatim: bridge.status)
                if bridge.active {
                    if let code = bridge.code {
                        Text("Envie o comando abaixo em conversa privada com seu bot em até 5 minutos.")
                        Text(verbatim: "/start " + code).monospaced().textSelection(.enabled)
                        Button("Copiar comando") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString("/start " + code, forType: .string)
                        }
                    }
                    Button("Desconectar e apagar token", role: .destructive) { bridge.disconnect() }
                } else {
                    Link("Criar bot com @BotFather usando /newbot", destination: URL(string: "https://t.me/BotFather")!)
                    SecureField("Token do bot", text: $token)
                    Button("Parear") { bridge.pair(token); token = "" }.disabled(token.isEmpty)
                }
            }
            Text("A conta pareada pode comandar este Mac e aprovar ações. A conversa é separada e usa as permissões do assistente. Mantenha o Mac acordado e o app aberto.")
                .foregroundStyle(.secondary)
        }.formStyle(.grouped)
    }
}
