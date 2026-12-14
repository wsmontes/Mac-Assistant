import SwiftUI
import UniformTypeIdentifiers
import WhisperMacCore

@MainActor
final class TranscriptionViewModel: ObservableObject {
    @Published var fileURL: URL?
    @Published var model: WhisperModel = .base
    @Published var language: String = "auto"
    @Published var segments: [Segment] = []
    @Published var isWorking = false
    @Published var errorMessage: String?

    private let transcriber = Transcriber()

    func run() {
        guard let fileURL else { return }
        isWorking = true
        errorMessage = nil
        segments = []
        let model = model
        let language = language == "auto" ? nil : language
        Task {
            do {
                segments = try await transcriber.transcribe(fileURL: fileURL, model: model, language: language)
            } catch {
                errorMessage = error.localizedDescription
            }
            isWorking = false
        }
    }

    func export(_ format: OutputFormat) {
        guard let fileURL else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = fileURL.deletingPathExtension().lastPathComponent + "." + format.fileExtension
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try format.render(segments).write(to: url, atomically: true, encoding: .utf8)
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

struct ContentView: View {
    @StateObject private var vm = TranscriptionViewModel()
    private let languages = [("auto", "Auto-detect"), ("pt", "Português"), ("en", "English"), ("es", "Español")]

    var body: some View {
        VStack(spacing: 12) {
            dropZone
            HStack {
                Picker("Model", selection: $vm.model) {
                    ForEach(WhisperModel.allCases) { Text($0.displayName).tag($0) }
                }
                Picker("Language", selection: $vm.language) {
                    ForEach(languages, id: \.0) { Text($0.1).tag($0.0) }
                }
                Button("Transcribe") { vm.run() }
                    .disabled(vm.fileURL == nil || vm.isWorking)
            }
            if vm.isWorking { ProgressView("Transcribing… the first run downloads the model.") }
            if let error = vm.errorMessage { Text(error).foregroundStyle(.red) }
            List(vm.segments.indices, id: \.self) { Text(vm.segments[$0].text) }
            HStack {
                ForEach(OutputFormat.allCases) { format in
                    Button("Export .\(format.fileExtension)") { vm.export(format) }
                        .disabled(vm.segments.isEmpty)
                }
            }
        }
        .padding()
    }

    private var dropZone: some View {
        RoundedRectangle(cornerRadius: 12)
            .strokeBorder(style: StrokeStyle(lineWidth: 2, dash: [6]))
            .foregroundStyle(.secondary)
            .frame(height: 90)
            .overlay(Text(vm.fileURL?.lastPathComponent ?? "Drop an audio or video file here"))
            .onDrop(of: [.fileURL], isTargeted: nil) { providers in
                providers.first?.loadItem(forTypeIdentifier: UTType.fileURL.identifier) { item, _ in
                    guard let data = item as? Data, let url = URL(dataRepresentation: data, relativeTo: nil) else { return }
                    Task { @MainActor in vm.fileURL = url }
                }
                return true
            }
    }
}
