import Foundation
import UniformTypeIdentifiers

public struct ScanResult: Sendable {
    /// Audio and video files to transcribe on their own.
    public var media: [URL] = []
    /// WhatsApp exports, as folders or .zip files.
    public var chats: [URL] = []
    public var skippedCount = 0

    public var isEmpty: Bool { media.isEmpty && chats.isEmpty }
}

/// Walks files and folders, including every subfolder, and sorts what it finds.
public enum FolderScanner {
    public static func isMedia(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        if AttachmentKind.audioExtensions.contains(ext) || AttachmentKind.videoExtensions.contains(ext) { return true }
        guard let type = UTType(filenameExtension: ext) else { return false }
        return type.conforms(to: .audio) || type.conforms(to: .movie)
    }

    public static func scan(_ urls: [URL]) -> ScanResult {
        var result = ScanResult()
        for url in urls { scan(url, into: &result) }
        result.media.sort { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
        result.chats.sort { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
        return result
    }

    private static func scan(_ url: URL, into result: inout ScanResult) {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return }

        if !isDirectory.boolValue {
            if url.pathExtension.lowercased() == "zip", WhatsAppExport.isExport(url) {
                result.chats.append(url)
            } else if isMedia(url) {
                result.media.append(url)
            } else {
                result.skippedCount += 1
            }
            return
        }

        // A folder that is itself a WhatsApp export is taken whole: its media belongs to the chat.
        if WhatsAppExport.isExport(url) {
            result.chats.append(url)
            return
        }

        guard let items = try? FileManager.default.contentsOfDirectory(
            at: url, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else { return }
        for item in items { scan(item, into: &result) }
    }
}
