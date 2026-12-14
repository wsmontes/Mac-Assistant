import AppKit
import AssistantCore

/// The right-click Services menu: ask about the selected text, or send files to the assistant, from any app.
final class ServicesProvider: NSObject {
    @objc func askSelection(_ pasteboard: NSPasteboard, userData: String, error: AutoreleasingUnsafeMutablePointer<NSString>) {
        guard let text = pasteboard.string(forType: .string), !text.isEmpty else { return }
        Task { @MainActor in
            AppModel.composer.text = "About this text:\n\n“\(String(text.prefix(4000)))”\n\n"
            QuickPanelController.shared.show()
        }
    }

    @objc func sendFiles(_ pasteboard: NSPasteboard, userData: String, error: AutoreleasingUnsafeMutablePointer<NSString>) {
        let urls = (pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        guard !urls.isEmpty else { return }
        Task { @MainActor in
            AppModel.composer.attach(urls)
            QuickPanelController.shared.show()
        }
    }
}
