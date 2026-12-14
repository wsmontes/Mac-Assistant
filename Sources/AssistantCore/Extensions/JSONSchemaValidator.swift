import Foundation

/// A small JSON Schema (draft 2020-12) validator covering the keywords extension manifests use:
/// type, required, properties, additionalProperties, items, enum, const, pattern, minLength, maxLength,
/// minimum, maximum, minItems, maxItems. Unknown keywords are ignored.
public struct JSONSchemaValidator: Sendable {
    public let schema: JSONValue

    public init(schema: JSONValue) { self.schema = schema }

    /// Human-readable problems, each starting with a JSON pointer. Empty means valid.
    public func validate(_ value: JSONValue) -> [String] {
        var errors: [String] = []
        check(value, against: schema, path: "", errors: &errors)
        return errors
    }

    private func typeName(_ v: JSONValue) -> String {
        switch v {
        case .null: "null"
        case .bool: "boolean"
        case .number(let n): n == n.rounded() ? "integer" : "number"
        case .string: "string"
        case .array: "array"
        case .object: "object"
        }
    }

    private func matches(_ v: JSONValue, type: String) -> Bool {
        let actual = typeName(v)
        return actual == type || (type == "number" && actual == "integer")
    }

    private func check(_ value: JSONValue, against schema: JSONValue, path: String, errors: inout [String]) {
        guard case .object(let rules) = schema else { return }
        let here = path.isEmpty ? "/" : path

        if let type = rules["type"] {
            let allowed = type.array?.compactMap(\.string) ?? type.string.map { [$0] } ?? []
            if !allowed.isEmpty, !allowed.contains(where: { matches(value, type: $0) }) {
                errors.append("\(here): expected \(allowed.joined(separator: " or ")), found \(typeName(value))")
                return
            }
        }
        if let const = rules["const"], const != value { errors.append("\(here): must be \(const.serialized())") }
        if let options = rules["enum"]?.array, !options.contains(value) {
            errors.append("\(here): must be one of \(options.map { $0.serialized() }.joined(separator: ", "))")
        }

        switch value {
        case .string(let s):
            if let min = rules["minLength"]?.int, s.count < min { errors.append("\(here): shorter than \(min) characters") }
            if let max = rules["maxLength"]?.int, s.count > max { errors.append("\(here): longer than \(max) characters") }
            if let pattern = rules["pattern"]?.string, let regex = try? NSRegularExpression(pattern: pattern),
               regex.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) == nil {
                errors.append("\(here): \"\(s)\" does not match \(pattern)")
            }
        case .number(let n):
            if let min = rules["minimum"]?.double, n < min { errors.append("\(here): below \(min)") }
            if let max = rules["maximum"]?.double, n > max { errors.append("\(here): above \(max)") }
        case .array(let items):
            if let min = rules["minItems"]?.int, items.count < min { errors.append("\(here): needs at least \(min) items") }
            if let max = rules["maxItems"]?.int, items.count > max { errors.append("\(here): allows at most \(max) items") }
            if let itemSchema = rules["items"] {
                for (index, item) in items.enumerated() { check(item, against: itemSchema, path: "\(path)/\(index)", errors: &errors) }
            }
        case .object(let object):
            for key in rules["required"]?.array?.compactMap(\.string) ?? [] where object[key] == nil {
                errors.append("\(path)/\(key): required but missing")
            }
            let properties = rules["properties"]?.object ?? [:]
            for (key, child) in object {
                if let sub = properties[key] {
                    check(child, against: sub, path: "\(path)/\(key)", errors: &errors)
                } else if let extra = rules["additionalProperties"] {
                    if extra.bool == false { errors.append("\(path)/\(key): not allowed here") }
                    else if case .object = extra { check(child, against: extra, path: "\(path)/\(key)", errors: &errors) }
                }
            }
        default:
            break
        }
    }
}
