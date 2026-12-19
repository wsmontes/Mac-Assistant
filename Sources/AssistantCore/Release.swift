import Foundation

/// A version published on GitHub.
public struct Release: Equatable, Sendable {
    public var version: String
    public var page: URL

    public static let latest = URL(string: "https://api.github.com/repos/wsmontes/Mac-Assistant/releases/latest")!

    public init?(json: Data) {
        guard let value = try? JSONDecoder().decode(JSONValue.self, from: json), let tag = value["tag_name"]?.string,
              let page = value["html_url"]?.string.flatMap(URL.init(string:)), page.scheme == "https", page.host == "github.com" else { return nil }
        version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        self.page = page
    }

    /// Compares the numbers, so 0.10.0 is newer than 0.9.1.
    public func isNewer(than current: String) -> Bool {
        func numbers(_ text: String) -> [Int] { text.split(separator: "-")[0].split(separator: ".").map { Int($0) ?? 0 } }
        guard !version.isEmpty, !current.isEmpty else { return false }
        let new = numbers(version), old = numbers(current)
        for index in 0..<max(new.count, old.count) {
            let a = index < new.count ? new[index] : 0, b = index < old.count ? old[index] : 0
            if a != b { return a > b }
        }
        return false
    }
}
