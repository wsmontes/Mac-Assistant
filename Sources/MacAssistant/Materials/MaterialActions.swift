import AppKit
import AssistantCore
import PDFKit

/// SwiftUI has a Material too. In this app the word means something the assistant made.
typealias Material = AssistantCore.Material

/// What can be done with a material, from anywhere in the app.
@MainActor
enum MaterialActions {
    static func problem(_ error: Error) { Notifier.post(id: UUID(), heading: String(localized: "That did not work"), body: error.localizedDescription) }

    /// Writes a new file and never replaces one. The tool server asks for this too, so the folder must be one that exists.
    static func export(_ id: String, format: String, folder: String) async throws -> URL {
        guard let material = Mind.shared.material(id), let store = Mind.shared.materials else { throw MaterialError("No material with id \(id).") }
        guard let format = MaterialRenderer.Format(rawValue: format) else { throw MaterialError("Unknown format \(format).") }
        let target = folder.isEmpty ? store.folder.appendingPathComponent("Exports", isDirectory: true) : URL(fileURLWithPath: folder, isDirectory: true)
        if folder.isEmpty { try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true) }
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: target.path, isDirectory: &isFolder), isFolder.boolValue else { throw MaterialError("\(target.path) is not a folder.") }
        let data = try await MaterialRenderer.export(material, as: format)
        let name = material.file.deletingPathExtension().lastPathComponent
        var file = target.appendingPathComponent("\(name).\(format.rawValue)"), number = 2
        while FileManager.default.fileExists(atPath: file.path) { file = target.appendingPathComponent("\(name) \(number).\(format.rawValue)"); number += 1 }
        try data.write(to: file, options: .withoutOverwriting)
        return file
    }

    /// Asks where, then saves.
    static func export(_ material: Material, as format: MaterialRenderer.Format) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(material.file.deletingPathExtension().lastPathComponent).\(format.rawValue)"
        panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let file = panel.url else { return }
        Task {
            do {
                try await MaterialRenderer.export(material, as: format).write(to: file, options: .atomic)
                NSWorkspace.shared.activateFileViewerSelecting([file])
            } catch { problem(error) }
        }
    }

    static func copy(_ material: Material, asPicture: Bool = false, done: @escaping () -> Void = {}) {
        Task { do { try await MaterialRenderer.copy(material, asPicture: asPicture); done() } catch { problem(error) } }
    }

    static func print(_ material: Material) {
        Task {
            do {
                let data = MaterialRenderer.formats(for: material).contains(.pdf) ? try await MaterialRenderer.export(material, as: .pdf) : try Data(contentsOf: material.file)
                let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString)").appendingPathComponent("\(material.file.deletingPathExtension().lastPathComponent).pdf")
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: file)
                guard let document = PrintablePDF(file) else { throw MaterialError(String(localized: "It could not be printed.")) }
                document.run()
            } catch { problem(error) }
        }
    }

    /// Asks before it goes, since the versions go with it.
    static func remove(_ items: [Material]) {
        guard let first = items.first else { return }
        let alert = NSAlert()
        alert.messageText = items.count == 1 ? String(localized: "Move “\(first.title)” to the Trash?") : String(localized: "Move \(items.count) materials to the Trash?")
        alert.informativeText = String(localized: "Its earlier versions go too. You can bring them back from the Trash.")
        alert.addButton(withTitle: String(localized: "Move to Trash"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        for item in items {
            MaterialWindows.shared.close(item.id)
            do { try Mind.shared.materials?.remove(item.id) } catch { problem(error) }
            if AppModel.navigation.selection == .material(item.id) { AppModel.navigation.selection = .materials }
        }
        Mind.shared.refresh()
    }

    // MARK: Work for the assistant

    /// Each of these becomes a background task, so the window stays usable. Returns its number.
    @discardableResult
    private static func start(_ instructions: String, details: String) -> Int? {
        if let problem = AppModel.companion.tasks.start(instructions, details: details) {
            Notifier.post(id: UUID(), heading: String(localized: "The task could not start"), body: problem)
            return nil
        }
        return AppModel.companion.tasks.tasks.last?.number
    }

    static func change(_ material: Material, _ wish: String) -> Int? {
        start(wish, details: "This is about the material \(material.id), “\(material.title)”. Read it with material_read and change that same one with material_update.")
    }

    static func combine(_ items: [Material], _ wish: String) -> Int? {
        let list = items.map { "- \($0.id): \($0.title) (.\($0.fileExtension))" }.joined(separator: "\n")
        return start(wish.isEmpty ? String(localized: "Combine these materials into one, in the form that fits them best.") : wish, details: "Materials to use, read with material_read. Save the result with material_save and give these ids as sources:\n" + list)
    }

    static func keepUpdated(_ material: Material, schedule: Schedule) {
        do {
            _ = try AppModel.companion.routines.add(title: String(localized: "Update “\(material.title)”"), prompt: String(localized: "Bring the material \(material.id), “\(material.title)”, up to date: read it, look up what changed since, and correct it with material_update, saying in the note what changed. Keep its form. If nothing changed, leave it and end with quiet."), schedule: schedule)
        } catch { problem(error) }
    }
}

@MainActor
private struct PrintablePDF {
    let document: PDFDocument
    init?(_ file: URL) { guard let document = PDFDocument(url: file) else { return nil }; self.document = document }
    func run() {
        let info = NSPrintInfo.shared
        guard let operation = document.printOperation(for: info, scalingMode: .pageScaleDownToFit, autoRotate: true) else { return }
        operation.run()
    }
}
