import Foundation

/// The outcome of one pass through an automation's steps. `item` is the file for batch runs.
public struct AutomationRun: Sendable {
    public var item: String?
    public var steps: [String: JSONValue] = [:]
    public var error: String?
}

extension ExtensionStore {
    /// Runs an automation. Without `batch` it makes one pass; with it, one pass per file under the folder, subfolders included.
    public func runAutomation(extension id: String, automation name: String, input: JSONValue,
                              app: (@Sendable (String, JSONValue) async throws -> JSONValue)? = nil,
                              progress: (@Sendable (Int, Int) -> Void)? = nil) async throws -> [AutomationRun] {
        let info = try self.info(id: id)
        guard let manifest = info.manifest else { throw ExtensionError.invalid("\(id) has problems: \(info.problems.joined(separator: " "))") }
        guard let automation = manifest.automations?.first(where: { $0.id == name }) else {
            throw ExtensionError.notFound("\(id) has no automation named \"\(name)\".")
        }
        if let schema = automation.inputSchema {
            let problems = JSONSchemaValidator(schema: schema).validate(input)
            if !problems.isEmpty { throw ExtensionError.invalid("Input does not match: " + problems.joined(separator: " ")) }
        }

        var items: [JSONValue?] = [nil]
        if let batch = automation.batch {
            guard let folder = Self.resolve(.string(batch.folder), context: ["input": input]).string else {
                throw ExtensionError.invalid("batch.folder could not be resolved.")
            }
            items = try Self.files(in: folder, extensions: batch.extensions ?? []).map { .some($0) }
        }

        var runs: [AutomationRun] = []
        for (index, item) in items.enumerated() {
            progress?(index, items.count)
            var context: [String: JSONValue] = ["input": input, "steps": [:]]
            if let item { context["item"] = item }
            var run = AutomationRun(item: item?["path"]?.string)
            for step in automation.steps {
                do {
                    let stepInput = Self.resolve(step.input ?? [:], context: context)
                    let (targetID, tool) = step.tool.contains("/")
                        ? (String(step.tool.split(separator: "/", maxSplits: 1)[0]), String(step.tool.split(separator: "/", maxSplits: 1)[1]))
                        : (id, step.tool)
                    let output: JSONValue
                    if targetID == "app" {
                        guard let app, Self.appTools.contains(tool) else { throw ExtensionError.invalid("app/\(tool) cannot be used here.") }
                        output = try await app(tool, stepInput)
                    } else { output = try await runTool(extension: targetID, tool: tool, input: stepInput) }
                    run.steps[step.id] = output
                    var steps = context["steps"]?.object ?? [:]
                    steps[step.id] = output
                    context["steps"] = .object(steps)
                } catch {
                    run.error = "\(step.id): \(error.localizedDescription)"
                    if step.continueOnError != true { break }
                }
            }
            runs.append(run)
        }
        progress?(items.count, items.count)
        return runs
    }

    static func files(in folder: String, extensions: [String]) throws -> [JSONValue] {
        let url = URL(fileURLWithPath: (folder as NSString).expandingTildeInPath, isDirectory: true)
        guard let walker = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]) else {
            throw ExtensionError.invalid("Cannot read folder \(folder).")
        }
        let wanted = Set(extensions.map { $0.lowercased() })
        var found: [URL] = []
        for case let file as URL in walker {
            guard (try? file.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { continue }
            if wanted.isEmpty || wanted.contains(file.pathExtension.lowercased()) { found.append(file) }
        }
        found.sort { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
        return found.map {
            ["path": .string($0.path), "name": .string($0.lastPathComponent),
             "stem": .string($0.deletingPathExtension().lastPathComponent), "extension": .string($0.pathExtension.lowercased()),
             "folder": .string($0.deletingLastPathComponent().path)]
        }
    }

    /// Replaces `{{a.b.c}}` in every string. A string that is only one placeholder keeps the value's JSON type.
    static func resolve(_ value: JSONValue, context: [String: JSONValue]) -> JSONValue {
        switch value {
        case .array(let a): return .array(a.map { resolve($0, context: context) })
        case .object(let o): return .object(o.mapValues { resolve($0, context: context) })
        case .string(let s):
            let whole = try? NSRegularExpression(pattern: "^\\{\\{\\s*([A-Za-z0-9_.]+)\\s*\\}\\}$")
            if let m = whole?.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)), let r = Range(m.range(at: 1), in: s) {
                return lookup(String(s[r]), context) ?? .null
            }
            guard let any = try? NSRegularExpression(pattern: "\\{\\{\\s*([A-Za-z0-9_.]+)\\s*\\}\\}") else { return value }
            var out = s
            for m in any.matches(in: s, range: NSRange(s.startIndex..., in: s)).reversed() {
                guard let whole = Range(m.range, in: out), let r = Range(m.range(at: 1), in: s) else { continue }
                let found = lookup(String(s[r]), context)
                let text: String
                switch found {
                case .string(let t): text = t
                case .number(let n): text = n == n.rounded() ? String(Int(n)) : String(n)
                case .bool(let b): text = String(b)
                case .none, .null: text = ""
                default: text = found?.serialized() ?? ""
                }
                out.replaceSubrange(whole, with: text)
            }
            return .string(out)
        default: return value
        }
    }

    private static func lookup(_ path: String, _ context: [String: JSONValue]) -> JSONValue? {
        var current: JSONValue? = .object(context)
        for part in path.split(separator: ".") { current = current?[String(part)] }
        return current
    }
}
