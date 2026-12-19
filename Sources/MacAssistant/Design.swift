import AppKit
import SwiftUI

/// Shared look: quiet surfaces, one accent, generous spacing, system type.
enum Design {
    static let radius: CGFloat = 12
    static let pagePadding: CGFloat = 28
}

extension View {
    /// A soft raised surface for grouped content.
    func surface(padding: CGFloat = 14, radius: CGFloat = Design.radius) -> some View {
        self.padding(padding)
            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: radius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(.primary.opacity(0.05)))
    }
}

/// A rounded tile holding an SF Symbol, used for apps and sections.
struct IconTile: View {
    let symbol: String
    var size: CGFloat = 40
    var tint: Color = .accentColor

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.46, weight: .regular))
            .symbolRenderingMode(.hierarchical)
            .foregroundStyle(tint)
            .frame(width: size, height: size)
            .background(tint.opacity(0.13), in: RoundedRectangle(cornerRadius: size * 0.27, style: .continuous))
            .accessibilityHidden(true)
    }
}

struct PageHeader: View {
    let title: LocalizedStringKey
    var subtitle: LocalizedStringKey?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.largeTitle.weight(.semibold))
            if let subtitle { Text(subtitle).font(.title3).foregroundStyle(.secondary) }
        }
    }
}

/// A small label-with-icon button used for quick choices.
struct Pill: View {
    let title: String
    var symbol: String?
    var tint: Color = .secondary

    var body: some View {
        HStack(spacing: 5) {
            if let symbol { Image(systemName: symbol).imageScale(.small) }
            Text(title).lineLimit(1)
        }
        .font(.callout)
        .foregroundStyle(tint)
        .padding(.horizontal, 10).padding(.vertical, 5)
        .background(.quaternary.opacity(0.5), in: Capsule())
    }
}

func greeting(for date: Date = Date()) -> String {
    switch Calendar.current.component(.hour, from: date) {
    case 5..<12: String(localized: "Good morning")
    case 12..<18: String(localized: "Good afternoon")
    default: String(localized: "Good evening")
    }
}

/// "mcp__mac_assistant_extension_create pomodoro ..." becomes "Extension create pomodoro ...".
func friendlyStep(_ title: String) -> String {
    var text = title.trimmingCharacters(in: .whitespaces)
    if text.hasPrefix("$ ") { text.removeFirst(2) }
    if let range = text.range(of: "mcp__mac_assistant_") {
        text = String(text[range.upperBound...])
        if let space = text.firstIndex(of: " ") {
            let name = text[..<space].replacingOccurrences(of: "_", with: " ")
            text = name.prefix(1).uppercased() + name.dropFirst() + text[space...]
        } else {
            text = text.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }
    return text
}
