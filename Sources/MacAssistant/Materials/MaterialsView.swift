import AssistantCore
import SwiftUI

extension Material.Kind {
    var label: String {
        switch self {
        case .page: String(localized: "Pages")
        case .document: String(localized: "Documents")
        case .table: String(localized: "Tables")
        case .image: String(localized: "Images")
        case .file: String(localized: "Files")
        }
    }
    var symbol: String {
        switch self {
        case .page: "chart.bar.doc.horizontal"
        case .document: "doc.text"
        case .table: "tablecells"
        case .image: "photo"
        case .file: "doc"
        }
    }
}

/// Everything that was made, to find, open, combine and take elsewhere.
struct MaterialsView: View {
    @Environment(Navigation.self) private var navigation
    @Environment(Composer.self) private var composer
    private let mind = Mind.shared
    @State private var query = ""
    @State private var kind: Material.Kind?
    @State private var selected: [String] = []
    @State private var selecting = false
    @State private var wish = ""

    private var shown: [Material] {
        let found = query.isEmpty ? mind.library : mind.materials?.all(matching: query) ?? []
        return found.filter { kind == nil || $0.kind == kind }
    }
    private var chosen: [Material] { selected.compactMap(mind.material) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                PageHeader(title: "Materials", subtitle: "Everything we made, ready to open, change, combine and send.")
                if mind.library.isEmpty {
                    ContentUnavailableView {
                        Label("Nothing here yet", systemImage: "square.stack.3d.up")
                    } description: {
                        Text("Ask for an infographic, a report, a table or a plan, and it stays here.")
                    } actions: {
                        Button("Ask for Something") { navigation.selection = .assistant }
                    }
                    .frame(maxWidth: .infinity).padding(.top, 50)
                } else {
                    filters
                    if shown.isEmpty {
                        ContentUnavailableView.search(text: query).frame(maxWidth: .infinity).padding(.top, 40)
                    } else {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 190, maximum: 280), spacing: 18, alignment: .top)], spacing: 22) {
                            ForEach(shown) { item in
                                MaterialTile(material: item, mark: selecting ? selected.firstIndex(of: item.id).map { $0 + 1 } ?? 0 : nil) {
                                    if selecting { toggle(item.id) } else { navigation.selection = .material(item.id) }
                                }
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: 1180).frame(maxWidth: .infinity, alignment: .leading)
            .padding(Design.pagePadding)
        }
        .searchable(text: $query, placement: .toolbar, prompt: "Search titles and contents")
        .navigationTitle("Materials")
        .toolbar {
            ToolbarItemGroup {
                Toggle(isOn: $selecting.animation(.easeOut(duration: 0.15))) { Label("Select", systemImage: "checkmark.circle") }.help("Choose several to combine").disabled(mind.library.isEmpty)
                Button { if let folder = mind.materials?.folder { NSWorkspace.shared.open(folder) } } label: { Label("Show in Finder", systemImage: "folder") }.help("Open the folder where they live").disabled(mind.library.isEmpty)
            }
        }
        .onChange(of: selecting) { if !selecting { selected = [] } }
        .safeAreaInset(edge: .bottom) { if selecting { combineBar } }
    }

    private func toggle(_ id: String) { if let index = selected.firstIndex(of: id) { selected.remove(at: index) } else { selected.append(id) } }

    private var filters: some View {
        let kinds = Material.Kind.allCases.filter { kind in mind.library.contains { $0.kind == kind } }
        return HStack(spacing: 6) {
            chip(String(localized: "All"), nil)
            if kinds.count > 1 { ForEach(kinds, id: \.self) { chip($0.label, $0) } }
        }
    }

    private func chip(_ title: String, _ value: Material.Kind?) -> some View {
        Button { kind = value } label: {
            Text(title).font(.callout).padding(.horizontal, 11).padding(.vertical, 5)
                .background(kind == value ? AnyShapeStyle(Color.accentColor.opacity(0.16)) : AnyShapeStyle(.quaternary.opacity(0.5)), in: Capsule())
                .foregroundStyle(kind == value ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
        }
        .buttonStyle(.plain).accessibilityAddTraits(kind == value ? .isSelected : [])
    }

    private var combineBar: some View {
        HStack(spacing: 12) {
            Text(selected.isEmpty ? String(localized: "Choose what to combine") : String(localized: "\(selected.count) chosen")).font(.callout.weight(.medium)).fixedSize()
            TextField("What to make from them, for example “a two-page report”", text: $wish).textFieldStyle(.roundedBorder).onSubmit(combine)
            Button("Combine", action: combine).buttonStyle(.borderedProminent).disabled(selected.count < 2)
            Menu {
                Button("Add to Message") { composer.attach(chosen.map(\.file)); selecting = false; navigation.selection = .assistant }
                Button("Move to Trash…", role: .destructive) { MaterialActions.remove(chosen); selected = [] }
            } label: { Image(systemName: "ellipsis") }
                .menuIndicator(.hidden).fixedSize().disabled(selected.isEmpty).accessibilityLabel("More")
        }
        .padding(.horizontal, 18).padding(.vertical, 12).background(.bar).overlay(alignment: .top) { Divider() }
    }

    private func combine() {
        guard selected.count >= 2 else { return }
        if let number = MaterialActions.combine(chosen, wish.trimmingCharacters(in: .whitespacesAndNewlines)) { wish = ""; selecting = false; navigation.selection = .task(number) }
    }
}

/// A picture of the material, its name and when it changed. Drags out as the file it is.
struct MaterialTile: View {
    let material: Material
    /// nil outside selection; 0 when not chosen; otherwise the place in the order.
    var mark: Int?
    let open: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: open) {
            VStack(alignment: .leading, spacing: 9) {
                MaterialCover(material: material)
                    .aspectRatio(1.39, contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder((mark ?? 0) > 0 ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary.opacity(hovering ? 0.2 : 0.1)), lineWidth: (mark ?? 0) > 0 ? 3 : 1))
                    .shadow(color: .black.opacity(hovering ? 0.16 : 0.07), radius: hovering ? 9 : 4, y: hovering ? 4 : 2)
                    .overlay(alignment: .topTrailing) { if let mark { badge(mark) } }
                VStack(alignment: .leading, spacing: 2) {
                    Text(material.title).font(.callout.weight(.medium)).lineLimit(2).multilineTextAlignment(.leading)
                    Text("\(material.fileExtension.uppercased()) · \(material.updated.formatted(.relative(presentation: .named)))").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.14), value: hovering)
        .onDrag { NSItemProvider(contentsOf: material.file) ?? NSItemProvider() }
        .help(material.summary.isEmpty ? material.title : material.summary)
        .contextMenu { MaterialContext(material: material) }
        .accessibilityLabel("\(material.title), \(material.fileExtension)")
        .accessibilityAddTraits((mark ?? 0) > 0 ? .isSelected : [])
    }

    private func badge(_ number: Int) -> some View {
        ZStack {
            Circle().fill(number > 0 ? AnyShapeStyle(.tint) : AnyShapeStyle(.regularMaterial))
            Circle().strokeBorder(.white, lineWidth: 1.5)
            if number > 0 { Text("\(number)").font(.caption.weight(.bold)).foregroundStyle(.white) }
        }
        .frame(width: 24, height: 24).padding(8)
    }
}

struct MaterialCover: View {
    let material: Material
    private let thumbnails = Thumbnails.shared

    var body: some View {
        if let image = thumbnails.image(for: material) {
            GeometryReader { space in
                Image(nsImage: image).resizable().aspectRatio(contentMode: .fill).frame(width: space.size.width, height: space.size.height, alignment: .top).clipped()
            }
            .background(.white)
        } else {
            ZStack { Rectangle().fill(.quaternary.opacity(0.5)); Image(systemName: material.kind.symbol).font(.system(size: 26, weight: .light)).foregroundStyle(.tertiary) }
        }
    }
}

struct MaterialContext: View {
    let material: Material
    var body: some View {
        Button("Open") { AppModel.show(.material(material.id)) }
        Button("Open in Its Own Window") { MaterialWindows.shared.show(material.id) }
        Divider()
        Button("Copy") { MaterialActions.copy(material) }
        if !MaterialRenderer.formats(for: material).isEmpty { Menu("Export") { ExportButtons(material: material) } }
        Button("Add to Message") { AppModel.composer.attach([material.file]); AppModel.show(.assistant) }
        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([material.file]) }
        Divider()
        Button("Move to Trash…", role: .destructive) { MaterialActions.remove([material]) }
    }
}

/// What a turn of the conversation made, right under the answer.
struct MaterialCards: View {
    let ids: [String]

    var body: some View {
        let made = ids.compactMap { Mind.shared.material($0) }
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 310, maximum: 460), spacing: 12, alignment: .top)], alignment: .leading, spacing: 12) {
            ForEach(made) { material in MaterialCard(material: material) }
        }
        .frame(maxWidth: 720, alignment: .leading)
    }
}

struct MaterialCard: View {
    let material: Material
    @State private var copied = false
    @State private var hovering = false

    private var meta: String {
        var parts = [material.fileExtension.uppercased()]
        if material.version > 1 { parts.append(String(localized: "Version \(material.version)")) }
        parts.append(material.updated.formatted(.relative(presentation: .named)))
        return parts.joined(separator: " · ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button { MaterialWindows.shared.show(material.id) } label: {
                HStack(alignment: .top, spacing: 12) {
                    MaterialCover(material: material)
                        .frame(width: 128, height: 92)
                        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(.primary.opacity(0.1)))
                        .shadow(color: .black.opacity(hovering ? 0.15 : 0.06), radius: hovering ? 6 : 3, y: 2)
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 5) {
                            Image(systemName: material.kind.symbol).font(.system(size: 10, weight: .semibold))
                            Text(material.kind.label).font(.system(size: 10.5, weight: .semibold))
                            Spacer(minLength: 0)
                        }
                        .foregroundStyle(.secondary)
                        .textCase(.uppercase)
                        .tracking(0.5)
                        Text(material.title).font(.body.weight(.semibold)).foregroundStyle(.primary).lineLimit(2).multilineTextAlignment(.leading)
                        if !material.summary.isEmpty {
                            Text(material.summary).font(.caption).foregroundStyle(.secondary).lineLimit(2).multilineTextAlignment(.leading)
                        }
                        Spacer(minLength: 0)
                        Text(meta).font(.caption2).foregroundStyle(.tertiary).lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain).accessibilityLabel(String(localized: "Open \(material.title)"))
            HStack(spacing: 4) {
                Button { MaterialWindows.shared.show(material.id) } label: { Label("Open", systemImage: "arrow.up.forward.square") }
                    .controlSize(.small).buttonStyle(.bordered).help("Open it in a window of its own")
                Spacer(minLength: 0)
                Button { MaterialActions.copy(material) { copied = true; Task { try? await Task.sleep(nanoseconds: 1_500_000_000); copied = false } } } label: { Image(systemName: copied ? "checkmark" : "doc.on.doc").frame(width: 22, height: 22) }
                    .help("Copy").accessibilityLabel("Copy")
                if !MaterialRenderer.formats(for: material).isEmpty {
                    Menu { ExportButtons(material: material) } label: { Image(systemName: "square.and.arrow.down").frame(width: 22, height: 22) }
                        .menuStyle(.button).menuIndicator(.hidden).help("Save as another kind of file").accessibilityLabel("Export")
                }
                ShareLink(item: material.file) { Image(systemName: "square.and.arrow.up").frame(width: 22, height: 22) }
                    .help("Send it with another app").accessibilityLabel("Share")
            }
            .buttonStyle(.borderless).fixedSize()
        }
        .padding(12)
        .background(.quaternary.opacity(hovering ? 0.5 : 0.3), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(.primary.opacity(hovering ? 0.14 : 0.05)))
        .frame(maxWidth: 460, alignment: .leading)
        .onHover { value in
            withAnimation(.easeOut(duration: 0.14)) { hovering = value }
        }
        .onDrag { NSItemProvider(contentsOf: material.file) ?? NSItemProvider() }
        .contextMenu { MaterialContext(material: material) }
    }
}
