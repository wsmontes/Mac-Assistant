import Foundation
import CryptoKit

public enum ExtensionNetworkError: LocalizedError {
    case onlyHTTPS
    case hostNotAllowed(String)
    case redirectBlocked(String)
    case responseTooLarge
    case transport(String)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .onlyHTTPS: return "Only https addresses can be fetched."
        case .hostNotAllowed(let host): return "Not allowed: \(host) is not listed in permissions.network."
        case .redirectBlocked(let reason): return "Redirect blocked: \(reason)"
        case .responseTooLarge: return "The response is larger than 5 MB."
        case .transport(let message): return message
        case .cancelled: return "Request cancelled."
        }
    }
}

/// Every request and every redirect hop of `assistant.http.fetch` must stay on https and on a host
/// explicitly listed in the extension's approved manifest.
public enum ExtensionNetworkPolicy {
    public static func validate(_ url: URL?, allowedHosts: [String]) throws {
        guard let url, url.scheme?.lowercased() == "https", let host = url.host?.lowercased(), !host.isEmpty else {
            throw ExtensionNetworkError.onlyHTTPS
        }
        guard url.user == nil, url.password == nil else {
            throw ExtensionNetworkError.transport("URLs with embedded credentials are not allowed.")
        }
        let allowed = Set(allowedHosts.map { $0.lowercased() })
        guard allowed.contains(host) else { throw ExtensionNetworkError.hostNotAllowed(host) }
    }

    public static func validateRedirect(from old: URL?, to new: URL?, allowedHosts: [String]) throws {
        try validate(new, allowedHosts: allowedHosts)
        guard old != nil else { return }
    }
}

public struct ExtensionHTTPResponse: Sendable {
    public var status: Int
    public var headers: [String: String]
    public var body: Data
}

/// Capped, redirect-checking HTTPS client for extensions. Redirects to hosts outside the approved
/// list (or to plain http), oversized bodies and cancellation all fail instead of silently following.
public enum ExtensionHTTPClient {
    public static func fetch(url: URL, method: String = "GET", headers: [String: String] = [:],
                             body: Data? = nil, allowedHosts: [String], maxBytes: Int = 5_000_000,
                             timeout: TimeInterval = 30, maximumRedirects: Int = 5,
                             protocolClasses: [AnyClass]? = nil) async throws -> ExtensionHTTPResponse {
        try ExtensionNetworkPolicy.validate(url, allowedHosts: allowedHosts)
        var request = URLRequest(url: url)
        request.httpMethod = method.uppercased()
        request.timeoutInterval = timeout
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        request.httpBody = body

        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        configuration.waitsForConnectivity = false
        configuration.httpShouldSetCookies = false
        if let protocolClasses { configuration.protocolClasses = protocolClasses }

        let delegate = Delegate(allowedHosts: allowedHosts, maxBytes: maxBytes, maximumRedirects: maximumRedirects, timeout: timeout)
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        delegate.session = session
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<ExtensionHTTPResponse, Error>) in
                delegate.continuation = continuation
                let task = session.dataTask(with: request)
                delegate.task = task
                task.resume()
            }
        } onCancel: {
            delegate.cancel()
        }
    }

    private final class Delegate: NSObject, URLSessionDataDelegate, URLSessionTaskDelegate, @unchecked Sendable {
        let allowedHosts: [String]
        let maxBytes: Int
        let maximumRedirects: Int
        let timeout: TimeInterval
        var session: URLSession?
        var task: URLSessionDataTask?
        var continuation: CheckedContinuation<ExtensionHTTPResponse, Error>?
        private let lock = NSLock()
        private var data = Data()
        private var response: HTTPURLResponse?
        private var blocked: ExtensionNetworkError?
        private var redirects = 0
        private var finished = false

        init(allowedHosts: [String], maxBytes: Int, maximumRedirects: Int, timeout: TimeInterval) {
            self.allowedHosts = allowedHosts
            self.maxBytes = max(0, maxBytes)
            self.maximumRedirects = maximumRedirects
            self.timeout = timeout
        }

        func cancel() {
            lock.lock()
            let task = self.task
            lock.unlock()
            task?.cancel()
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            lock.lock()
            redirects += 1
            let count = redirects
            if count > maximumRedirects {
                blocked = .redirectBlocked("too many redirects.")
                lock.unlock()
                completionHandler(nil)
                return
            }
            do {
                try ExtensionNetworkPolicy.validateRedirect(from: response.url, to: request.url, allowedHosts: allowedHosts)
                lock.unlock()
                completionHandler(request)
            } catch {
                blocked = (error as? ExtensionNetworkError) ?? .redirectBlocked(error.localizedDescription)
                lock.unlock()
                completionHandler(nil)
            }
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            lock.lock()
            if let http = response as? HTTPURLResponse { self.response = http }
            lock.unlock()
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            lock.lock()
            if blocked != nil {
                lock.unlock()
                return
            }
            if self.data.count + data.count > maxBytes {
                blocked = .responseTooLarge
                lock.unlock()
                dataTask.cancel()
                return
            }
            self.data.append(data)
            lock.unlock()
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            lock.lock()
            guard !finished else { lock.unlock(); return }
            finished = true
            let continuation = self.continuation
            self.continuation = nil
            let blocked = self.blocked
            let data = self.data
            let response = self.response
            lock.unlock()
            session.finishTasksAndInvalidate()
            if let blocked {
                continuation?.resume(throwing: blocked)
                return
            }
            if let error {
                if (error as? URLError)?.code == .cancelled {
                    continuation?.resume(throwing: ExtensionNetworkError.cancelled)
                } else {
                    continuation?.resume(throwing: ExtensionNetworkError.transport(error.localizedDescription))
                }
                return
            }
            guard let response else {
                continuation?.resume(throwing: ExtensionNetworkError.transport("No response."))
                return
            }
            var headers: [String: String] = [:]
            for (key, value) in response.allHeaderFields { headers["\(key)".lowercased()] = "\(value)" }
            continuation?.resume(returning: ExtensionHTTPResponse(status: response.statusCode, headers: headers, body: data))
        }
    }
}

/// Identifies exactly which code and permissions the user approved for an extension. Any file edit
/// changes the fingerprint, so the next open asks for approval again.
public enum ExtensionApproval {
    public static func permissionsFingerprint(_ permissions: ExtensionPermissions) -> String {
        let value: JSONValue = ["folders": .array(permissions.folders.sorted().map { .string($0) }),
                                "network": .array(permissions.network.sorted().map { .string($0) }),
                                "scripts": .bool(permissions.scripts), "notifications": .bool(permissions.notifications)]
        return value.serialized()
    }

    /// SHA256 over every regular file in the extension folder (excluding `.git` and symlinks), sorted by path.
    public static func codeHash(directory: URL) -> String {
        var hasher = SHA256()
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(at: directory, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles]) else {
            return SHA256.hash(data: Data(directory.lastPathComponent.utf8)).map { String(format: "%02x", $0) }.joined()
        }
        var files: [(relative: String, url: URL)] = []
        for case let url as URL in enumerator {
            if url.pathComponents.contains(".git") { enumerator.skipDescendants(); continue }
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values?.isRegularFile == true, values?.isSymbolicLink != true else { continue }
            let relative = String(url.path.dropFirst(directory.path.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            files.append((relative, url))
        }
        for file in files.sorted(by: { $0.relative < $1.relative }) {
            hasher.update(data: Data(file.relative.utf8))
            hasher.update(data: Data([0]))
            if let data = try? Data(contentsOf: file.url) { hasher.update(data: data) }
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    public static func fingerprint(permissions: ExtensionPermissions, directory: URL) -> String {
        let value: JSONValue = ["permissions": .string(permissionsFingerprint(permissions)), "code": .string(codeHash(directory: directory))]
        return value.serialized()
    }
}
