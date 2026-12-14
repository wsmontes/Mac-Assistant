import Foundation

/// What a spoken sentence asks for while the assistant may already be busy with other work.
/// Decided with fixed rules on text already transcribed on this Mac, so interrupting costs no model call and no delay.
public enum VoiceIntent: Equatable, Sendable {
    /// Stop talking and stop the task in focus, or the numbered task.
    case stop(task: Int?)
    case stopAll
    case status(task: Int?)
    case approve
    case deny
    /// Change a running task. `task` nil means the one most recently worked on.
    case steer(task: Int?, text: String)
    /// Start a new task.
    case delegate(String)
}

public enum VoiceIntentParser {
    private static let stopAll: Set<String> = [
        "para tudo", "pare tudo", "cancela tudo", "cancelar tudo", "cancela todas", "para todas", "cancela todas as tarefas",
        "stop everything", "cancel everything", "stop all", "cancel all",
    ]
    private static let status: Set<String> = [
        "status", "como esta indo", "como esta indo isso", "como estao as tarefas", "quais tarefas", "o que voce esta fazendo",
        "o que esta fazendo", "em que pe esta", "how is it going", "what are you doing", "what are you working on", "status report",
    ]
    private static let approve: Set<String> = [
        "sim", "pode", "pode fazer", "pode sim", "aprovo", "aprova", "aprovado", "autorizo", "autorizado", "ok", "claro",
        "yes", "go ahead", "approved", "allow", "do it",
    ]
    private static let deny: Set<String> = [
        "nao", "nao pode", "nega", "negado", "recuso", "nao faca", "no", "deny", "denied", "dont", "do not",
    ]
    private static let redirectCues = [
        "na verdade", "mudanca de plano", "muda o plano", "mudei de ideia", "muda de ideia", "espera", "espere", "aguarda",
        "em vez disso", "ao inves disso", "esquece", "esqueca", "deixa pra la", "alem disso", "tambem",
        "actually", "change of plan", "change the plan", "wait", "instead", "forget it", "forget that", "scratch that", "also",
    ]
    private static let numbers: [String: Int] = [
        "um": 1, "uma": 1, "1": 1, "one": 1, "dois": 2, "duas": 2, "2": 2, "two": 2,
        "tres": 3, "3": 3, "three": 3, "quatro": 4, "4": 4, "four": 4, "cinco": 5, "5": 5, "five": 5,
    ]

    public static func parse(_ text: String, hasPendingApproval: Bool, hasActiveTasks: Bool) -> VoiceIntent {
        let words = WakeWordMatcher.normalize(text)
        if stopAll.contains(words) { return .stopAll }
        if WakeWordMatcher.isStop(text) { return .stop(task: nil) }
        if hasPendingApproval {
            if approve.contains(words) { return .approve }
            if deny.contains(words) { return .deny }
        }
        let parts = words.split(separator: " ").map(String.init)
        // "cancela a tarefa dois"
        if let task = taskNumber(in: parts), let verb = parts.first, ["cancela", "cancelar", "para", "pare", "stop", "cancel"].contains(verb), parts.count <= 5 {
            return .stop(task: task)
        }
        if status.contains(words) { return .status(task: nil) }
        if let task = taskNumber(in: parts), parts.count <= 7, parts.contains(where: { ["status", "indo", "going", "andamento"].contains($0) }) {
            return .status(task: task)
        }
        guard hasActiveTasks else { return .delegate(text) }
        // "na tarefa dois, procura também ..." / "task 2: ..."
        if let (task, rest) = addressedTask(text) { return .steer(task: task, text: rest) }
        if redirectCues.contains(where: { words == $0 || words.hasPrefix($0 + " ") }) { return .steer(task: nil, text: text) }
        return .delegate(text)
    }

    private static func taskNumber(in parts: [String]) -> Int? {
        guard let index = parts.firstIndex(where: { $0 == "tarefa" || $0 == "task" }), index + 1 < parts.count else { return nil }
        return numbers[parts[index + 1]]
    }

    /// Splits "na tarefa dois, faz X" into (2, "faz X").
    private static func addressedTask(_ text: String) -> (Int, String)? {
        let tokens = text.split(whereSeparator: \.isWhitespace).map(String.init)
        var i = 0
        if let first = tokens.first, ["na", "in", "on", "para", "pra"].contains(WakeWordMatcher.normalize(first)) { i = 1 }
        guard i + 1 < tokens.count, ["tarefa", "task"].contains(WakeWordMatcher.normalize(tokens[i])),
              let number = numbers[WakeWordMatcher.normalize(tokens[i + 1])] else { return nil }
        var rest = tokens[(i + 2)...].joined(separator: " ")
        while let c = rest.first, ",.:;! ".contains(c) { rest.removeFirst() }
        return rest.isEmpty ? nil : (number, rest)
    }
}
