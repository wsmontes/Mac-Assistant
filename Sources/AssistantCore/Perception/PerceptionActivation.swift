import Foundation

/// A tool event from the agent stream that may start or continue task-scoped observation.
public struct PerceptionToolSignal: Equatable, Sendable {
    public enum Kind: String, Sendable {
        case started
        case refresh
        case completed
        case ended
        case cancelled
    }

    public var kind: Kind
    public var taskID: String
    public var objective: String
    public var context: String?
    public var target: PerceptionTarget?
    public var toolName: String?
    public var title: String?

    public init(kind: Kind, taskID: String, objective: String, context: String? = nil,
                target: PerceptionTarget? = nil, toolName: String? = nil, title: String? = nil) {
        self.kind = kind
        self.taskID = taskID
        self.objective = objective
        self.context = context
        self.target = target
        self.toolName = toolName
        self.title = title
    }
}

public struct PerceptionActivation: Equatable, Sendable {
    public var target: PerceptionTarget
    public var context: String?

    public init(target: PerceptionTarget, context: String? = nil) {
        self.target = target
        self.context = context
    }
}

/// Decides when a tool event authorizes observing a browser/window.
/// Only explicit live-view or browser operations activate perception; generic shell/file/desktop tools do not.
public enum PerceptionActivationPolicy {
    private static let browserToolNames: Set<String> = [
        "browser", "browser_attach", "browser_open", "browser_navigate", "browser_eval", "browser_click",
        "browser_type", "browser_tabs", "browser_screenshot", "browser_snapshot", "launch_browser",
        "navigate_browser", "evaluate_browser", "browser_attach", "browser_open_tab", "browser_close",
    ]
    private static let computerUseTools: Set<String> = [
        "observe_ui", "act_ui", "find_roots", "search_ui", "expand_ui", "inspect_ui", "read_text", "wait_for",
    ]
    private static let browserWords = ["chrome", "chromium", "safari", "firefox", "edge", "browser", "navegador"]

    public static func canonicalToolName(_ raw: String?) -> String {
        guard let raw else { return "" }
        return raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static func matchesTool(_ raw: String, set: Set<String>) -> Bool {
        let name = canonicalToolName(raw)
        if set.contains(name) { return true }
        // MCP namespacing such as mcp__omp_cua__observe_ui or mcp__mac_assistant__live_view_show.
        if let suffix = name.components(separatedBy: "__").last, set.contains(suffix) { return true }
        return false
    }

    private static func isBrowserHint(_ text: String) -> Bool {
        let lowered = text.lowercased()
        return browserWords.contains { lowered.contains($0) }
    }

    public static func detect(name: String?, title: String?, kind: String?, rawInput: JSONValue?,
                              defaultBrowserApp: String) -> PerceptionActivation? {
        let toolName = canonicalToolName(name)
        let combined = [toolName, title ?? ""].joined(separator: " ")

        if combined.contains("live_view_show") || (combined.contains("live view") && combined.contains("show")) {
            guard let app = rawInput?["app"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines), !app.isEmpty else { return nil }
            let window = rawInput?["window"]?.string ?? rawInput?["title"]?.string
            let caption = rawInput?["caption"]?.string
            return PerceptionActivation(target: PerceptionTarget(app: app, windowTitle: window), context: caption)
        }

        let titleLower = (title ?? "").lowercased()
        let titleNamesBrowserTool = titleLower.hasPrefix("browser")
            || titleLower.contains("browser:")
            || titleLower.contains("navigate_browser")
            || titleLower.contains("browser_attach")
        if matchesTool(toolName, set: browserToolNames) || toolName.contains("browser") || titleNamesBrowserTool {
            let app = rawInput?["app"]?.string ?? rawInput?["browser"]?.string ?? defaultBrowserApp
            let window = rawInput?["window"]?.string ?? rawInput?["tab_title"]?.string
            let urlValue = rawInput?["url"]?.string ?? rawInput?["target"]?.string
            let url = urlValue?.hasPrefix("http") == true ? urlValue : nil
            let context = rawInput?["caption"]?.string ?? rawInput?["instruction"]?.string ?? url
            return PerceptionActivation(target: PerceptionTarget(app: app, windowTitle: window, url: url), context: context)
        }

        // Code that opens or drives a page through OMP's `browser` helper.
        if let code = rawInput?["code"]?.string, code.contains("browser.open(") || code.contains("browser.tab(") {
            return PerceptionActivation(target: PerceptionTarget(app: defaultBrowserApp), context: rawInput?["title"]?.string)
        }

        if matchesTool(toolName, set: computerUseTools) {
            // omp-cua can target arbitrary apps. Only activate when the event names a browser/app explicitly.
            if let app = rawInput?["app"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines), !app.isEmpty {
                let window = rawInput?["window"]?.string ?? rawInput?["title"]?.string
                let url = rawInput?["url"]?.string
                return PerceptionActivation(target: PerceptionTarget(app: app, windowTitle: window, url: url),
                                            context: rawInput?["caption"]?.string)
            }
            if isBrowserHint(combined) || rawInput?["url"]?.string?.hasPrefix("http") == true {
                let window = rawInput?["window"]?.string ?? rawInput?["title"]?.string
                let url = rawInput?["url"]?.string
                return PerceptionActivation(target: PerceptionTarget(app: defaultBrowserApp, windowTitle: window, url: url),
                                            context: rawInput?["title"]?.string ?? url)
            }
        }
        return nil
    }

    public static func isLiveViewTool(name: String?, title: String?) -> Bool {
        let combined = "\(canonicalToolName(name)) \(title ?? "")".lowercased()
        return combined.contains("live_view_")
    }

    public static func isNavigationLike(name: String?, title: String?) -> Bool {
        let combined = "\(canonicalToolName(name)) \(title ?? "")".lowercased()
        let markers = ["navigate", "browser", "live_view_caption", "observe_ui", "act_ui", "open", "goto", "click", "scroll"]
        return markers.contains { combined.contains($0) }
    }
}
