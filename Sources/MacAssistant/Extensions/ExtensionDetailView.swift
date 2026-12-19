import AssistantCore
import SwiftUI

struct ExtensionDetailView: View {
    let info: ExtensionInfo
    @Environment(ExtensionHost.self) private var host
    @State private var message: String?
    @State private var versions: [(hash: String, date: String, message: String)] = []

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                header
                if !info.problems.isEmpty { problems }
                if let manifest = info.manifest {
                    if let windows = manifest.windows, !windows.isEmpty { windowsSection(windows) }
                    if let tools = manifest.tools, !tools.isEmpty { toolsSection(tools) }
                    permissionsSection(manifest.allPermissions)
                }
                historySection
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .navigationTitle(info.displayName)
        .toolbar {
            ToolbarItemGroup {
                Button { host.revealInFinder(info) } label: { Label("Show in Finder", systemImage: "folder") }.help("Show the files")
                Button(role: .destructive) { host.remove(info) } label: { Label("Remove", systemImage: "trash") }.help("Move this extension to the Trash")
            }
        }
        .task(id: info.id) { versions = host.history(info) }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: info.manifest?.icon ?? "square.grid.2x2")
                .font(.system(size: 26, weight: .light)).foregroundStyle(.tint).frame(width: 44, height: 44)
                .background(.tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            VStack(alignment: .leading, spacing: 3) {
                Text(info.displayName).font(.title2.weight(.semibold))
                if let description = info.manifest?.description, !description.isEmpty { Text(description).foregroundStyle(.secondary) }
                if let version = info.manifest?.version { Text("Version \(version)").font(.caption).foregroundStyle(.tertiary) }
            }
        }
    }

    private var problems: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Needs fixes", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).font(.headline)
            ForEach(info.problems, id: \.self) { Text($0).font(.callout.monospaced()).foregroundStyle(.secondary).textSelection(.enabled) }
            Text("Ask the assistant to fix it, or edit the files.").font(.caption).foregroundStyle(.tertiary)
        }
        .padding(14).frame(maxWidth: .infinity, alignment: .leading)
        .background(.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func windowsSection(_ windows: [ExtensionWindow]) -> some View {
        section(String(localized: "Windows")) {
            ForEach(windows) { window in
                HStack {
                    Text(window.title)
                    Spacer()
                    Button("Open") { message = host.openWindow(extensionID: info.id, windowID: window.id) }
                }
            }
            if let message { Text(message).font(.caption).foregroundStyle(.orange) }
        }
    }

    private func toolsSection(_ tools: [ExtensionTool]) -> some View {
        section(String(localized: "Tools")) {
            ForEach(tools) { tool in
                VStack(alignment: .leading, spacing: 1) {
                    Text(tool.name).font(.callout.monospaced())
                    Text(tool.description).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func permissionsSection(_ permissions: ExtensionPermissions) -> some View {
        section(String(localized: "Permissions")) {
            if permissions.isEmpty {
                Text("None. It only draws its own windows.").foregroundStyle(.secondary)
            } else {
                ForEach(permissions.summary, id: \.self) { Label($0, systemImage: "checkmark.shield").foregroundStyle(.secondary) }
            }
        }
    }

    private var historySection: some View {
        section(String(localized: "History")) {
            if versions.isEmpty { Text("No saved versions yet.").foregroundStyle(.secondary) }
            ForEach(Array(versions.enumerated()), id: \.offset) { index, version in
                HStack {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(version.message)
                        Text(version.date).font(.caption).foregroundStyle(.tertiary)
                    }
                    Spacer()
                    if index > 0 { Button("Restore") { host.revert(info, to: version.hash); versions = host.history(info) }.controlSize(.small) }
                    else { Text("Current").font(.caption).foregroundStyle(.tertiary) }
                }
            }
        }
    }

    private func section<Content: View>(_ title: String, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline)
            VStack(alignment: .leading, spacing: 8, content: content)
                .padding(14).frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
    }
}
