import Foundation

/// Locates Whisper models. Models shipped inside the app are used first, so the app works
/// offline from the first launch. Anything else is downloaded to Application Support.
///
/// Both roots use the Hugging Face layout WhisperKit expects:
/// `<root>/models/argmaxinc/whisperkit-coreml/openai_whisper-<variant>` for the model and
/// `<root>/models/openai/whisper-<size>` for the tokenizer.
public enum ModelStore {
    static let modelRepoPath = "models/argmaxinc/whisperkit-coreml"

    /// `MacAssistant.app/Contents/Resources/Models`
    /// Helper tools inside the app cannot rely on `Bundle.main`, so the app passes the path in `ASSISTANT_BUNDLED_MODELS`.
    public static var bundledRoot: URL? {
        if let path = ProcessInfo.processInfo.environment["ASSISTANT_BUNDLED_MODELS"], !path.isEmpty {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return Bundle.main.resourceURL?.appendingPathComponent("Models", isDirectory: true)
    }

    /// `~/Library/Application Support/MacAssistant/Models`, or the folder in `ASSISTANT_MODELS_DIR`.
    public static var downloadRoot: URL {
        if let custom = ProcessInfo.processInfo.environment["ASSISTANT_MODELS_DIR"], !custom.isEmpty {
            return URL(fileURLWithPath: custom, isDirectory: true)
        }
        return FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MacAssistant/Models", isDirectory: true)
    }

    /// Returns the root that already contains this model, bundled one first.
    static func existingRoot(for model: WhisperModel) -> URL? {
        let candidates = [bundledRoot, downloadRoot].compactMap { $0 }
        return candidates.first {
            FileManager.default.fileExists(atPath: modelFolder(for: model, in: $0).path)
        }
    }

    static func modelFolder(for model: WhisperModel, in root: URL) -> URL {
        root.appendingPathComponent(modelRepoPath)
            .appendingPathComponent("openai_whisper-\(model.rawValue)", isDirectory: true)
    }

    public static func isBundled(_ model: WhisperModel) -> Bool {
        guard let root = bundledRoot else { return false }
        return FileManager.default.fileExists(atPath: modelFolder(for: model, in: root).path)
    }
}
