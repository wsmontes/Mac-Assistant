import Darwin
import Foundation

/// Official UI-TARS-1.5 system prompt (V1.5, `en`, `normal`), with the task objective under `## User Instruction`.
/// Kept verbatim from `bytedance/UI-TARS-desktop` and the validated `/tmp/uitars-vision-lab` run.
public enum UITarsPrompt {
    public static func system(instruction: String) -> String {
        """
        You are a GUI agent. You are given a task and your action history, with screenshots. You need to perform the next action to complete the task.

        ## Output Format
        ```
        Thought: ...
        Action: ...
        ```

        ## Action Space

        click(start_box='<|box_start|>(x1,y1)<|box_end|>')
        left_double(start_box='<|box_start|>(x1,y1)<|box_end|>')
        right_single(start_box='<|box_start|>(x1,y1)<|box_end|>')
        drag(start_box='<|box_start|>(x1,y1)<|box_end|>', end_box='<|box_start|>(x3,y3)<|box_end|>')
        hotkey(key='ctrl c') # Split keys with a space and use lowercase. Also, do not use more than 3 keys in one hotkey action.
        type(content='xxx') # Use escape characters \\', \\", and \\n in content part to ensure we can parse the content in normal python string format. If you want to submit your input, use \\n at the end of content.
        scroll(start_box='<|box_start|>(x1,y1)<|box_end|>', direction='down or up or right or left') # Show more information on the `direction` side.
        wait() # Sleep for 5s and take a screenshot to check for any changes.
        finished()
        call_user() # Submit the task and call the user when the task is unsolvable, or when you need the user's help.

        ## Note
        - Use English in `Thought` part.
        - Generate a well-defined and practical strategy in the `Thought` section, summarizing your next move and its objective.

        ## User Instruction
        \(instruction)
        """
    }

    /// Objective passed to UI-TARS is capped and framed as a user task, not page content.
    public static func boundedInstruction(objective: String, context: String?, maxCharacters: Int = 1200) -> String {
        var text = objective.trimmingCharacters(in: .whitespacesAndNewlines)
        if let context = context?.trimmingCharacters(in: .whitespacesAndNewlines), !context.isEmpty {
            text += "\nCurrent step: \(context)"
        }
        return String(text.prefix(maxCharacters))
    }
}

// MARK: - Loopback policy

public enum PerceptionLoopback {
    public static let allowedHosts: Set<String> = ["127.0.0.1", "localhost", "::1", "[::1]"]

    public static func validate(_ endpoint: URL) throws -> URL {
        guard let scheme = endpoint.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            throw PerceptionError.invalidEndpoint(endpoint.absoluteString)
        }
        guard let host = endpoint.host?.lowercased(), allowedHosts.contains(host) else {
            throw PerceptionError.nonLocalEndpoint(endpoint.host ?? endpoint.absoluteString)
        }
        return endpoint
    }

    public static func completionsURL(from endpoint: URL) throws -> URL {
        let valid = try validate(endpoint)
        var components = URLComponents(url: valid, resolvingAgainstBaseURL: false)
        var path = components?.path ?? ""
        if !path.hasSuffix("/chat/completions") {
            if path.hasSuffix("/") { path.removeLast() }
            if !path.hasSuffix("/v1") { path += "/v1" }
            path += "/chat/completions"
        }
        components?.path = path
        guard let url = components?.url else { throw PerceptionError.invalidEndpoint(endpoint.absoluteString) }
        return url
    }

    public static func modelsURL(from endpoint: URL) throws -> URL {
        let valid = try validate(endpoint)
        var components = URLComponents()
        components.scheme = valid.scheme
        components.host = valid.host
        components.port = valid.port
        components.path = "/api/v0/models"
        guard let url = components.url else { throw PerceptionError.invalidEndpoint(endpoint.absoluteString) }
        return url
    }

    public static func v1ModelsURL(from endpoint: URL) throws -> URL {
        let valid = try validate(endpoint)
        var components = URLComponents(url: valid, resolvingAgainstBaseURL: false)
        var path = components?.path ?? ""
        if path.hasSuffix("/") { path.removeLast() }
        if !path.hasSuffix("/v1") { path += "/v1" }
        path += "/models"
        components?.path = path
        guard let url = components?.url else { throw PerceptionError.invalidEndpoint(endpoint.absoluteString) }
        return url
    }
}

// MARK: - Transport

public protocol PerceptionHTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

public struct URLSessionPerceptionTransport: PerceptionHTTPTransport {
    public init() {}

    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 90
        configuration.waitsForConnectivity = false
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw PerceptionError.badResponse("not an HTTP response")
        }
        return (data, http)
    }
}

// MARK: - LM Studio CLI model management

public struct LMStudioModelManager: Sendable {
    public typealias Runner = @Sendable (_ executable: String, _ arguments: [String], _ timeout: TimeInterval) async throws -> String
    public var lmsCandidates: [String]
    public var runner: Runner
    public var physicalMemoryBytes: @Sendable () -> UInt64
    public var availableMemoryBytes: @Sendable () -> UInt64

    public init(lmsCandidates: [String]? = nil, runner: Runner? = nil,
                physicalMemoryBytes: @escaping @Sendable () -> UInt64 = { ProcessInfo.processInfo.physicalMemory },
                availableMemoryBytes: @escaping @Sendable () -> UInt64 = { LMStudioModelManager.systemAvailableMemoryBytes() }) {
        if let lmsCandidates {
            self.lmsCandidates = lmsCandidates
        } else {
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            self.lmsCandidates = [
                "\(home)/.lmstudio/bin/lms",
                "/opt/homebrew/bin/lms",
                "/usr/local/bin/lms",
            ]
        }
        self.runner = runner ?? Self.defaultRunner
        self.physicalMemoryBytes = physicalMemoryBytes
        self.availableMemoryBytes = availableMemoryBytes
    }

    /// Free + inactive + speculative + purgeable pages from Mach VM statistics.
    /// Returns 0 on failure so the auto-load memory guard fails closed.
    public static func systemAvailableMemoryBytes() -> UInt64 {
        var stats = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)
        let host = mach_host_self()
        let result = withUnsafeMutablePointer(to: &stats) { pointer -> kern_return_t in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPointer in
                host_statistics64(host, HOST_VM_INFO64, intPointer, &count)
            }
        }
        mach_port_deallocate(mach_task_self_, host)
        guard result == KERN_SUCCESS else { return 0 }
        let pages = UInt64(stats.free_count) + UInt64(stats.inactive_count)
            + UInt64(stats.speculative_count) + UInt64(stats.purgeable_count)
        return pages * UInt64(vm_kernel_page_size)
    }

    public func executable() -> String? {
        lmsCandidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Loads the configured model only when the process has enough memory and the CLI is present.
    /// Uses a bounded context and optional TTL; never loads a second model alongside another one.
    public func load(model: String, contextTokens: Int, idleSeconds: Int, minimumAvailableBytes: UInt64) async throws {
        guard physicalMemoryBytes() >= UInt64(12 * 1024 * 1024 * 1024) else {
            throw PerceptionError.resourceLimit("less than 12 GiB physical memory")
        }
        let available = availableMemoryBytes()
        guard available >= minimumAvailableBytes else {
            let have = String(format: "%.1f", Double(available) / 1_073_741_824)
            let need = String(format: "%.1f", Double(minimumAvailableBytes) / 1_073_741_824)
            throw PerceptionError.resourceLimit("available memory \(have) GiB is below the \(need) GiB guard")
        }
        guard let executable = executable() else {
            throw PerceptionError.missingLMS(lmsCandidates.first ?? "lms")
        }
        var arguments = ["load", model, "-c", "\(max(1024, min(8192, contextTokens)))", "--gpu", "max"]
        if idleSeconds > 0 { arguments += ["--ttl", "\(idleSeconds)"] }
        arguments.append("-y")
        _ = try await runner(executable, arguments, 60)
    }

    public func unload(model: String) async throws {
        guard let executable = executable() else {
            throw PerceptionError.missingLMS(lmsCandidates.first ?? "lms")
        }
        _ = try await runner(executable, ["unload", model], 20)
    }

    public static let defaultRunner: Runner = { executable, arguments, timeout in
        try await withCheckedThrowingContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            var environment = ProcessInfo.processInfo.environment
            // The OMP harness exports Bun flags that break LM Studio's Bun-based CLI.
            environment.removeValue(forKey: "BUN_OPTIONS")
            environment.removeValue(forKey: "NODE_OPTIONS")
            process.environment = environment
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe
            do {
                try process.run()
            } catch {
                continuation.resume(throwing: PerceptionError.transport(error.localizedDescription))
                return
            }
            let timer = DispatchWorkItem {
                if process.isRunning { process.terminate() }
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: timer)
            DispatchQueue.global(qos: .utility).async {
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                timer.cancel()
                let text = String(decoding: data, as: UTF8.self)
                if process.terminationStatus == 0 {
                    continuation.resume(returning: text)
                } else {
                    continuation.resume(throwing: PerceptionError.transport("lms failed: \(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(300))"))
                }
            }
        }
    }
}

// MARK: - LM Studio local UI-TARS client

public actor LMStudioUITarsClient: UITarsInferring {
    private let transport: PerceptionHTTPTransport
    private let manager: LMStudioModelManager
    private let now: @Sendable () -> Date
    private var ownedByUs = false

    public init(transport: PerceptionHTTPTransport = URLSessionPerceptionTransport(),
                manager: LMStudioModelManager = LMStudioModelManager(),
                now: @escaping @Sendable () -> Date = Date.init) {
        self.transport = transport
        self.manager = manager
        self.now = now
    }

    public func probe(configuration: PerceptionConfiguration) async -> PerceptionModelStatus {
        let checkedAt = now()
        let endpointText = configuration.endpoint.absoluteString
        var status = PerceptionModelStatus(model: configuration.model, endpoint: endpointText,
                                           ownedByUs: ownedByUs, autoLoadEnabled: configuration.autoLoadModel,
                                           checkedAt: checkedAt)
        do {
            _ = try PerceptionLoopback.validate(configuration.endpoint)
            let modelsURL = try PerceptionLoopback.modelsURL(from: configuration.endpoint)
            var request = URLRequest(url: modelsURL)
            request.httpMethod = "GET"
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            let (data, response) = try await sendWithTimeout(request, timeout: 3)
            if (200...299).contains(response.statusCode),
               let root = try? JSONDecoder().decode(JSONValue.self, from: data),
               let entries = root["data"]?.array {
                let loaded = entries.filter { $0["state"]?.string == "loaded" }.compactMap { $0["id"]?.string }
                let found = entries.first { $0["id"]?.string == configuration.model }
                let isLoaded = found?["state"]?.string == "loaded"
                status.serverReachable = true
                status.loadedModels = loaded.sorted()
                status.available = found != nil
                status.loaded = isLoaded
                if isLoaded {
                    status.state = "loaded"
                } else if found == nil {
                    status.state = "modelNotFound"
                    status.detail = "Model \(configuration.model) is not available in LM Studio."
                } else if !loaded.isEmpty {
                    status.state = "otherModelLoaded"
                    status.detail = "Another model is loaded: \(loaded.joined(separator: ", "))."
                } else {
                    status.state = "notLoaded"
                    status.detail = "Model \(configuration.model) is downloaded but not loaded."
                }
                return status
            }
            // Older LM Studio builds may lack /api/v0/models; /v1/models is enough to prove reachability.
            let fallbackURL = try PerceptionLoopback.v1ModelsURL(from: configuration.endpoint)
            var fallback = URLRequest(url: fallbackURL)
            fallback.httpMethod = "GET"
            let (fallbackData, fallbackResponse) = try await sendWithTimeout(fallback, timeout: 3)
            guard (200...299).contains(fallbackResponse.statusCode),
                  let root = try? JSONDecoder().decode(JSONValue.self, from: fallbackData),
                  let entries = root["data"]?.array else {
                status.detail = "LM Studio models endpoint returned HTTP \(response.statusCode)."
                return status
            }
            let ids = entries.compactMap { $0["id"]?.string }
            status.serverReachable = true
            status.available = ids.contains(configuration.model)
            status.loaded = false
            status.state = status.available ? "loadedStateUnknown" : "modelNotFound"
            status.detail = status.available ? "Model listed; loaded state unknown." : "Model not listed."
            return status
        } catch let error as PerceptionError {
            if case .nonLocalEndpoint = error {
                status.state = "blockedNonLocal"
                status.detail = error.localizedDescription
            } else {
                status.state = "unavailable"
                status.detail = error.localizedDescription
            }
            return status
        } catch {
            // Distinguish a real loopback transport failure from the initial "unknown" placeholder.
            let ns = error as NSError
            let code = (error as? URLError)?.code.rawValue ?? ns.code
            status.state = "unavailable"
            status.detail = "Loopback probe failed at \(status.endpoint): \(error.localizedDescription) [\(ns.domain) \(code)]"
            return status
        }
    }

    public func ensureLoaded(configuration: PerceptionConfiguration) async -> PerceptionModelStatus {
        var status = await probe(configuration: configuration)
        if status.loaded { return status }
        if status.state == "blockedNonLocal" || !status.serverReachable { return status }
        if !status.loadedModels.isEmpty {
            status.detail = "Another model is loaded (\(status.loadedModels.joined(separator: ", "))); UI-TARS was not loaded."
            return status
        }
        guard configuration.autoLoadModel else {
            status.detail = status.available
                ? "Model \(configuration.model) is not loaded. Enable perception.autoLoadModel to load it."
                : (status.detail ?? "Model \(configuration.model) is not available.")
            return status
        }
        if status.state == "loadedStateUnknown" {
            status.detail = "Loaded state unknown; not auto-loading to avoid conflicting with another model process."
            return status
        }
        guard status.available else { return status }
        do {
            let minimumBytes = UInt64(configuration.minAvailableMemoryGB) * 1_073_741_824
            try await manager.load(model: configuration.model, contextTokens: configuration.contextTokens,
                                   idleSeconds: configuration.unloadOwnedAfterSeconds,
                                   minimumAvailableBytes: minimumBytes)
            ownedByUs = true
            status = await probe(configuration: configuration)
            status.ownedByUs = ownedByUs
            return status
        } catch {
            status.state = "loadFailed"
            status.detail = error.localizedDescription
            return status
        }
    }

    public func infer(imageData: Data, imageWidth: Int, imageHeight: Int, objective: String, context: String?,
                      configuration: PerceptionConfiguration) async throws -> UITarsInferenceResult {
        let url = try PerceptionLoopback.completionsURL(from: configuration.endpoint)
        let prompt = UITarsPrompt.system(instruction: UITarsPrompt.boundedInstruction(objective: objective, context: context))
        let dataURI = "data:image/png;base64," + imageData.base64EncodedString()
        let payload: JSONValue = [
            "model": .string(configuration.model),
            "messages": [
                [
                    "role": "user",
                    "content": [
                        ["type": "image_url", "image_url": ["url": .string(dataURI)]],
                        ["type": "text", "text": .string(prompt)],
                    ],
                ],
            ],
            "temperature": 0,
            "max_tokens": 384,
            "stream": false,
        ]
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(payload.serialized().utf8)
        let started = now()
        let (data, response) = try await sendWithTimeout(request, timeout: configuration.inferenceTimeoutSeconds)
        let latency = max(0, Int(now().timeIntervalSince(started) * 1000))
        guard (200...299).contains(response.statusCode) else {
            let body = String(decoding: data, as: UTF8.self).prefix(300)
            throw PerceptionError.badResponse("HTTP \(response.statusCode): \(body)")
        }
        guard let root = try? JSONDecoder().decode(JSONValue.self, from: data),
              let content = root["choices"]?[0]?["message"]?["content"]?.string else {
            throw PerceptionError.badResponse("missing choices[0].message.content")
        }
        let suggestion = UITarsActionParser.parse(content,
                                                  imageWidth: imageWidth > 0 ? imageWidth : nil,
                                                  imageHeight: imageHeight > 0 ? imageHeight : nil)
        let usage = root["usage"]
        return UITarsInferenceResult(raw: content, suggestion: suggestion, model: configuration.model,
                                     latencyMs: latency, promptTokens: usage?["prompt_tokens"]?.int,
                                     completionTokens: usage?["completion_tokens"]?.int)
    }

    public func unloadOwnedIfSafe(configuration: PerceptionConfiguration, activeScopes: Int) async {
        guard ownedByUs, activeScopes == 0 else { return }
        let status = await probe(configuration: configuration)
        // Never unload someone else's model or a shared process; only the exact model we loaded.
        guard status.loaded, status.loadedModels == [configuration.model], status.loadedModels.count == 1 else { return }
        do {
            try await manager.unload(model: configuration.model)
            ownedByUs = false
        } catch {
            // Safe to leave loaded; LM Studio's optional TTL will reclaim it.
        }
    }

    private func sendWithTimeout(_ request: URLRequest, timeout: TimeInterval) async throws -> (Data, HTTPURLResponse) {
        let bounded = max(0.05, timeout)
        return try await withThrowingTaskGroup(of: (Data, HTTPURLResponse).self) { group in
            group.addTask { [transport] in
                try await transport.send(request)
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(bounded * 1_000_000_000))
                throw PerceptionError.timeout(bounded)
            }
            do {
                guard let first = try await group.next() else { throw PerceptionError.badResponse("empty transport") }
                group.cancelAll()
                return first
            } catch {
                group.cancelAll()
                throw error
            }
        }
    }
}
