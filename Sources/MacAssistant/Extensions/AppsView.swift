import AssistantCore
import SwiftUI

/// Pictures of the apps' own windows, taken while they are open, so the list shows what each one is.
@MainActor @Observable
final class AppPictures {
    static let shared = AppPictures()
    private var images: [String: NSImage] = [:]
    private let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("MacAssistant/AppPictures", isDirectory: true)

    func image(_ id: String) -> NSImage? {
        if let image = images[id] { return image }
        return NSImage(contentsOf: folder.appendingPathComponent("\(id).png"))
    }

    func keep(_ image: NSImage, for id: String) {
        images[id] = image
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? image.png?.write(to: folder.appendingPathComponent("\(id).png"))
    }
}

/// The apps the assistant built, as things to open, and the tools it made for itself.
struct AppsView: View {
    @Environment(ExtensionHost.self) private var host
    @Environment(Navigation.self) private var navigation
    @Environment(Composer.self) private var composer
    @State private var problem: String?

    private var apps: [ExtensionInfo] { host.extensions.filter { !$0.id.hasPrefix("tool-") } }
    private var tools: [ExtensionInfo] { host.extensions.filter { $0.id.hasPrefix("tool-") } }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                PageHeader(title: "Apps", subtitle: "Small windows and tools made for you. Ask for another in plain words.")
                if let problem { Label(problem, systemImage: "exclamationmark.circle").font(.callout).foregroundStyle(.orange) }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 220, maximum: 320), spacing: 18, alignment: .top)], spacing: 22) {
                    ForEach(apps) { AppTile(info: $0, problem: $problem) }
                    Button { composer.text = String(localized: "Build me a small window that "); navigation.selection = .assistant } label: {
                        Color.clear.aspectRatio(1.5, contentMode: .fit).overlay {
                            VStack(spacing: 8) {
                                Image(systemName: "plus").font(.system(size: 26, weight: .light))
                                Text("New app").font(.callout.weight(.medium))
                            }
                            .foregroundStyle(.secondary)
                        }
                        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.tertiary, style: StrokeStyle(lineWidth: 1.2, dash: [6, 5])))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).frame(maxHeight: .infinity, alignment: .top)
                }
                toolSection
            }
            .frame(maxWidth: 1180).frame(maxWidth: .infinity, alignment: .leading)
            .padding(Design.pagePadding)
        }
        .navigationTitle("Apps")
    }

    private var toolSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Tools I made for myself").font(.headline)
            if tools.isEmpty {
                Text("When I repeat a step, I can turn it into a tool, test it and keep it. They show up here.").font(.callout).foregroundStyle(.secondary)
            } else {
                let record = ToolRecord().all()
                VStack(spacing: 0) {
                    ForEach(tools) { info in
                        Button { navigation.selection = .installed(info.id) } label: {
                            HStack(spacing: 12) {
                                IconTile(symbol: info.isValid ? info.manifest?.icon ?? "wrench.and.screwdriver" : "exclamationmark.triangle", size: 32, tint: info.isValid ? .accentColor : .orange)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(info.displayName).font(.body.weight(.medium))
                                    Text(info.manifest?.description ?? info.problems.first ?? "").font(.caption).foregroundStyle(.secondary).lineLimit(2)
                                }
                                Spacer()
                                if let entry = record[info.id] {
                                    Text(entry.failures == 0 ? String(localized: "Used \(entry.runs) times") : String(localized: "Used \(entry.runs) times, \(entry.failures) failed"))
                                        .font(.caption).foregroundStyle(entry.inARow > 0 ? AnyShapeStyle(.orange) : AnyShapeStyle(.tertiary))
                                }
                                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                            }
                            .padding(.vertical, 10).padding(.horizontal, 14).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        if info.id != tools.last?.id { Divider().padding(.leading, 58) }
                    }
                }
                .surface(padding: 0)
            }
        }
    }
}

struct AppTile: View {
    let info: ExtensionInfo
    @Binding var problem: String?
    @Environment(ExtensionHost.self) private var host
    @Environment(Navigation.self) private var navigation
    @State private var hovering = false

    private var opens: Bool { info.isValid && info.manifest?.windows?.isEmpty == false }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Button { if opens { problem = host.openWindow(extensionID: info.id) } else { navigation.selection = .installed(info.id) } } label: {
                picture.aspectRatio(1.5, contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.primary.opacity(hovering ? 0.2 : 0.1)))
                    .shadow(color: .black.opacity(hovering ? 0.18 : 0.08), radius: hovering ? 10 : 4, y: hovering ? 4 : 2)
            }
            .buttonStyle(.plain).accessibilityLabel(String(localized: "Open \(info.displayName)"))
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(info.displayName).font(.callout.weight(.medium)).lineLimit(1)
                    Text(info.isValid ? info.manifest?.description ?? "" : String(localized: "Needs fixes")).font(.caption).foregroundStyle(info.isValid ? AnyShapeStyle(.secondary) : AnyShapeStyle(.orange)).lineLimit(2)
                }
                Spacer(minLength: 0)
                Menu { AppMenu(info: info) } label: { Image(systemName: "ellipsis") }
                    .menuStyle(.button).buttonStyle(.borderless).menuIndicator(.hidden).fixedSize().accessibilityLabel("More")
            }
        }
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.14), value: hovering)
        .contextMenu { AppMenu(info: info) }
    }

    @ViewBuilder private var picture: some View {
        if let image = AppPictures.shared.image(info.id) {
            GeometryReader { space in Image(nsImage: image).resizable().aspectRatio(contentMode: .fill).frame(width: space.size.width, height: space.size.height, alignment: .top).clipped() }
        } else {
            ZStack {
                LinearGradient(colors: [.accentColor.opacity(0.16), .accentColor.opacity(0.05)], startPoint: .topLeading, endPoint: .bottomTrailing)
                Image(systemName: info.isValid ? info.manifest?.icon ?? "square.grid.2x2" : "exclamationmark.triangle").font(.system(size: 40, weight: .light)).foregroundStyle(.tint)
            }
        }
    }
}

private struct AppMenu: View {
    let info: ExtensionInfo
    @Environment(ExtensionHost.self) private var host
    var body: some View {
        if let windows = info.manifest?.windows, windows.count > 1, info.isValid {
            ForEach(windows) { window in Button(window.title) { host.openWindow(extensionID: info.id, windowID: window.id) } }
            Divider()
        }
        Button("Ask for a Change…") {
            AppModel.composer.text = String(localized: "Change the app “\(info.displayName)” (\(info.id)): ")
            AppModel.show(.assistant)
        }
        Button("Details and Versions") { AppModel.show(.installed(info.id)) }
        Button("Show in Finder") { host.revealInFinder(info) }
    }
}
