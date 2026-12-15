import Foundation

/// Official UI-TARS-1.5 / Qwen2.5-VL geometry and action parsing.
/// This module only parses evidence into suggestions. It has no action executor and cannot click or type.
public enum UITarsGeometry {
    public static let imageFactor = 28
    public static let minPixels = 100 * 28 * 28
    public static let maxPixels = 16384 * 28 * 28
    public static let maxRatio = 200

    /// Matches the official `smart_resize`: round to nearest multiple of 28, then respect pixel limits.
    /// Uses banker's rounding to match Python's `round`.
    public static func smartResize(height: Int, width: Int,
                                   factor: Int = imageFactor,
                                   minPixels: Int = minPixels,
                                   maxPixels: Int = maxPixels) -> (height: Int, width: Int)? {
        guard height > 0, width > 0 else { return nil }
        let h = Double(height), w = Double(width)
        guard max(h, w) / min(h, w) <= Double(maxRatio) else { return nil }
        var hBar = max(Double(factor), (h / Double(factor)).rounded(.toNearestOrEven) * Double(factor))
        var wBar = max(Double(factor), (w / Double(factor)).rounded(.toNearestOrEven) * Double(factor))
        let product = hBar * wBar
        if product > Double(maxPixels) {
            let beta = (h * w / Double(maxPixels)).squareRoot()
            hBar = max(Double(factor), (h / beta / Double(factor)).rounded(.down) * Double(factor))
            wBar = max(Double(factor), (w / beta / Double(factor)).rounded(.down) * Double(factor))
        } else if product < Double(minPixels) {
            let beta = (Double(minPixels) / (h * w)).squareRoot()
            hBar = max(Double(factor), (h * beta / Double(factor)).rounded(.up) * Double(factor))
            wBar = max(Double(factor), (w * beta / Double(factor)).rounded(.up) * Double(factor))
        }
        return (Int(hBar), Int(wBar))
    }
}

public enum UITarsActionParser {
    /// Parses the model's `Thought: ... Action: ...` response into a non-executable suggestion.
    /// Coordinates are normalized against `smart_resize` (V1.5), with optional conversion to original pixels.
    public static func parse(_ text: String, imageWidth: Int? = nil, imageHeight: Int? = nil) -> PerceptionSuggestion {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return PerceptionSuggestion(action: "unknown", rawAction: "", raw: text, parsed: false, parseError: "empty response")
        }

        var thought: String?
        var actionRegion = trimmed
        if let thoughtStart = trimmed.range(of: "Thought:") {
            let afterThought = trimmed[thoughtStart.upperBound...]
            if let actionStart = afterThought.range(of: "Action:") ?? afterThought.range(of: "Action：") {
                thought = String(afterThought[..<actionStart.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                actionRegion = String(afterThought[actionStart.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                thought = String(afterThought).trimmingCharacters(in: .whitespacesAndNewlines)
                actionRegion = ""
            }
        } else if let actionStart = trimmed.range(of: "Action:") ?? trimmed.range(of: "Action：") {
            actionRegion = String(trimmed[actionStart.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let firstBlock = actionRegion.components(separatedBy: "\n\n").first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let actionString = firstBlock.isEmpty ? actionRegion.trimmingCharacters(in: .whitespacesAndNewlines) : firstBlock
        guard let open = actionString.firstIndex(of: "("), let close = actionString.lastIndex(of: ")"), open < close else {
            return PerceptionSuggestion(action: "unknown", rawAction: actionString, thought: thought, raw: text,
                                        parsed: false, parseError: "not a function call: \(actionString.prefix(120))")
        }
        let name = String(actionString[..<open]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }) else {
            return PerceptionSuggestion(action: "unknown", rawAction: actionString, thought: thought, raw: text,
                                        parsed: false, parseError: "invalid action name: \(name.prefix(80))")
        }
        let argsString = String(actionString[actionString.index(after: open)..<close])
        let inputs = parseArguments(argsString)

        var suggestion = PerceptionSuggestion(action: name, rawAction: actionString, thought: thought,
                                              content: inputs["content"], direction: inputs["direction"],
                                              keys: inputs["hotkey"] ?? inputs["key"], raw: text, parsed: true)

        let coordinateKeys = ["start_box", "end_box", "point", "start_point", "end_point"]
        var coordinates: [String: [Double]] = [:]
        for key in coordinateKeys {
            if let raw = inputs[key], let values = parseCoordinates(raw), values.count >= 2 {
                coordinates[key] = Array(values.prefix(4))
            }
        }
        let primary = coordinates["start_box"] ?? coordinates["point"] ?? coordinates["start_point"]
        let requiresCoordinates: Set<String> = ["click", "left_double", "right_single", "scroll"]
        if requiresCoordinates.contains(name) && primary == nil {
            suggestion.parsed = false
            suggestion.parseError = "missing coordinates"
            return suggestion
        }
        if let primary {
            if let width = imageWidth, let height = imageHeight,
               let resized = UITarsGeometry.smartResize(height: height, width: width) {
                let nx = primary[0] / Double(resized.width)
                let ny = primary[1] / Double(resized.height)
                suggestion.pointNormalized = [nx, ny]
                suggestion.pointPixel = [nx * Double(width), ny * Double(height)]
            }
        }
        if let end = coordinates["end_box"] ?? coordinates["end_point"] {
            if let width = imageWidth, let height = imageHeight,
               let resized = UITarsGeometry.smartResize(height: height, width: width) {
                let nx = end[0] / Double(resized.width)
                let ny = end[1] / Double(resized.height)
                suggestion.endPointNormalized = [nx, ny]
                suggestion.endPointPixel = [nx * Double(width), ny * Double(height)]
            }
        }
        if name == "drag" && (primary == nil || (coordinates["end_box"] ?? coordinates["end_point"]) == nil) {
            suggestion.parsed = false
            suggestion.parseError = "drag needs start_box and end_box"
        }
        return suggestion
    }

    static func parseArguments(_ text: String) -> [String: String] {
        var result: [String: String] = [:]
        let chars = Array(text)
        var index = 0
        let count = chars.count

        func skipSeparators() {
            while index < count, chars[index] == " " || chars[index] == "," || chars[index] == "\n" || chars[index] == "\t" || chars[index] == "\r" {
                index += 1
            }
        }

        while index < count {
            skipSeparators()
            guard index < count else { break }
            let keyStart = index
            while index < count, chars[index].isLetter || chars[index].isNumber || chars[index] == "_" { index += 1 }
            guard index > keyStart else { break }
            let key = String(chars[keyStart..<index])
            while index < count, chars[index] == " " || chars[index] == "\t" { index += 1 }
            guard index < count, chars[index] == "=" else { break }
            index += 1
            while index < count, chars[index] == " " || chars[index] == "\t" { index += 1 }
            if index < count, chars[index] == "'" || chars[index] == "\"" {
                let quote = chars[index]
                index += 1
                var value = ""
                while index < count {
                    let ch = chars[index]
                    if ch == "\\" && index + 1 < count {
                        let next = chars[index + 1]
                        switch next {
                        case "n": value.append("\n")
                        case "t": value.append("\t")
                        default: value.append(next)
                        }
                        index += 2
                        continue
                    }
                    if ch == quote { index += 1; break }
                    value.append(ch)
                    index += 1
                }
                result[key] = value
            } else {
                let valueStart = index
                var depth = 0
                while index < count {
                    let ch = chars[index]
                    if ch == "(" || ch == "[" { depth += 1 }
                    else if ch == ")" || ch == "]" { depth -= 1 }
                    else if ch == "," && depth == 0 { break }
                    index += 1
                }
                result[key] = String(chars[valueStart..<index]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            while index < count, chars[index] == " " || chars[index] == "," || chars[index] == "\n" || chars[index] == "\t" || chars[index] == "\r" { index += 1 }
        }
        return result
    }

    /// Strips official box tokens and extracts numbers from `(x1,y1)`, `(x1,y1,x2,y2)` or `x1 y1`.
    static func parseCoordinates(_ raw: String) -> [Double]? {
        var cleaned = raw
        for token in ["<|box_start|>", "<|box_end|>", "<point>", "</point>", "(", ")", "[", "]", ","] {
            cleaned = cleaned.replacingOccurrences(of: token, with: " ")
        }
        var values: [Double] = []
        for part in cleaned.split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\t" || $0 == "\r" }) {
            if let value = Double(part) { values.append(value) }
        }
        return values.isEmpty ? nil : values
    }
}
