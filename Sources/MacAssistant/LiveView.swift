import AppKit
import AssistantCore
import CoreMedia
import Observation
import ScreenCaptureKit
import SwiftUI

/// A small floating window that mirrors what the assistant is doing in another app, even in another Space.
/// It stays above everything and follows you across Spaces, so you can keep working and glance at it.
@MainActor @Observable
final class LiveViewModel {
    enum Status: Equatable { case idle, waiting, live, needsPermission, notFound }
    var status: Status = .idle
    var app = ""
    var windowTitle: String?
    var caption = ""
    var pinned = false
}

@MainActor
final class LiveViewController {
    static let shared = LiveViewController()
    let model = LiveViewModel()
    private var panel: NSPanel?
    private let frameView = FrameLayerNSView()
    private var streamer: WindowStreamer?
    private var retry: Task<Void, Never>?
    private var hideTask: Task<Void, Never>?
    private var perceptionTaskID: String?

    static var settingsURL: URL { URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")! }

    /// Respects how closely the user chose to follow: quiet ignores it, glance offers it in a notification, watch shows it.
    func request(app: String, title: String?, caption: String, taskID: String? = nil, objective: String? = nil) {
        model.app = app
        model.windowTitle = title
        if !caption.isEmpty { model.caption = caption }
        perceptionTaskID = PerceptionService.shared.activateManual(taskID: taskID, app: app, windowTitle: title,
                                                                  caption: caption, objective: objective)
        switch AppModel.companion.config.string("follow.mode") {
        case "watch": showNow()
        case "glance": Notifier.liveViewAvailable(app: app, caption: model.caption)
        default: break
        }
    }

    func showNow() {
        hideTask?.cancel()
        guard !model.app.isEmpty else { return }
        if panel == nil { panel = makePanel() }
        position(panel!)
        panel!.orderFrontRegardless()
        startStreaming()
    }

    func setCaption(_ text: String) { model.caption = text }

    func hide(after delay: Double = 0) {
        hideTask?.cancel()
        guard !model.pinned || delay == 0 else { return }
        hideTask = Task { [weak self] in
            if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
            guard !Task.isCancelled else { return }
            self?.teardown()
        }
    }

    func turnFinished() { if panel?.isVisible == true { hide(after: 4) } }

    func takeOver() {
        AppModel.agent.cancel()
        let name = model.app.lowercased()
        NSWorkspace.shared.runningApplications.first { ($0.localizedName ?? "").lowercased().contains(name) }?.activate(options: [.activateAllWindows])
        teardown()
    }

    private func teardown() {
        retry?.cancel()
        if let perceptionTaskID { PerceptionService.shared.stop(taskID: perceptionTaskID) }
        perceptionTaskID = nil
        let streamer = streamer
        self.streamer = nil
        Task { await streamer?.stop() }
        frameView.layer?.contents = nil
        panel?.orderOut(nil)
        model.status = .idle
        model.caption = ""
        model.pinned = false
    }

    // MARK: Streaming

    private func startStreaming() {
        guard CGPreflightScreenCaptureAccess() else {
            model.status = .needsPermission
            CGRequestScreenCaptureAccess()
            return
        }
        model.status = .waiting
        retry?.cancel()
        let app = model.app, title = model.windowTitle
        retry = Task { [weak self] in
            // The window may not exist yet: look for it for a while.
            for _ in 0..<20 {
                guard let self, !Task.isCancelled else { return }
                let streamer = WindowStreamer { [weak self] surface in self?.frameView.layer?.contents = surface }
                if await streamer.start(app: app, title: title) {
                    self.streamer = streamer
                    self.model.status = .live
                    return
                }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
            self?.model.status = .notFound
        }
    }

    // MARK: Panel

    private func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 380, height: 286),
                            styleMask: [.borderless, .nonactivatingPanel, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        panel.level = .floating
        panel.hidesOnDeactivate = false   // these panels matter most while another app is in front
        panel.isFloatingPanel = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.isMovableByWindowBackground = true
        panel.isReleasedWhenClosed = false
        panel.contentAspectRatio = NSSize(width: 4, height: 3)
        panel.contentMinSize = NSSize(width: 280, height: 210)
        panel.contentView = NSHostingView(rootView: LiveViewPanel(model: model, frameView: frameView, agent: AppModel.agent,
                                                                    takeOver: { [weak self] in self?.takeOver() },
                                                                    close: { [weak self] in self?.hide() }))
        return panel
    }

    private func position(_ panel: NSPanel) {
        guard !panel.isVisible, let area = NSScreen.main?.visibleFrame else { return }
        panel.setFrameOrigin(NSPoint(x: area.maxX - panel.frame.width - 20, y: area.minY + 20))
    }
}

/// Captures one window with ScreenCaptureKit and hands each frame to a callback as an IOSurface.
final class WindowStreamer: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private var stream: SCStream?
    private let onFrame: @MainActor (IOSurface) -> Void
    private let queue = DispatchQueue(label: "live-view.frames")

    init(onFrame: @escaping @MainActor (IOSurface) -> Void) { self.onFrame = onFrame }

    /// - Returns: false when no matching window exists yet.
    func start(app: String, title: String?) async -> Bool {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false) else { return false }
        let needle = app.lowercased()
        let matches = content.windows.filter { window in
            guard window.windowLayer == 0, window.frame.width > 120, window.frame.height > 80 else { return false }
            let owner = window.owningApplication
            let named = (owner?.applicationName.lowercased().contains(needle) ?? false) || (owner?.bundleIdentifier.lowercased().contains(needle) ?? false)
            guard named else { return false }
            if let title, !title.isEmpty { return (window.title ?? "").localizedCaseInsensitiveContains(title) }
            return true
        }
        guard let window = matches.max(by: { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }) else { return false }

        let configuration = SCStreamConfiguration()
        let width = min(960, window.frame.width * 2)
        configuration.width = Int(width)
        configuration.height = Int(width * window.frame.height / window.frame.width)
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: 8)
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        configuration.showsCursor = true
        configuration.queueDepth = 3
        let stream = SCStream(filter: SCContentFilter(desktopIndependentWindow: window), configuration: configuration, delegate: self)
        do {
            try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
            try await stream.startCapture()
        } catch { return false }
        self.stream = stream
        return true
    }

    func stop() async {
        try? await stream?.stopCapture()
        stream = nil
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = attachments.first?[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
              let pixels = CMSampleBufferGetImageBuffer(sampleBuffer), let surface = CVPixelBufferGetIOSurface(pixels)?.takeUnretainedValue() else { return }
        let onFrame = onFrame
        DispatchQueue.main.async { MainActor.assumeIsolated { onFrame(surface) } }
    }
}

/// Shows IOSurface frames without copying them.
final class FrameLayerNSView: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.contentsGravity = .resizeAspect
        layer?.backgroundColor = NSColor.black.cgColor
    }
    required init?(coder: NSCoder) { fatalError() }
}

private struct FrameHost: NSViewRepresentable {
    let view: FrameLayerNSView
    func makeNSView(context: Context) -> FrameLayerNSView { view }
    func updateNSView(_ nsView: FrameLayerNSView, context: Context) {}
}

private struct LiveViewPanel: View {
    let model: LiveViewModel
    let frameView: FrameLayerNSView
    let agent: AgentSession
    let takeOver: () -> Void
    let close: () -> Void

    private var caption: String {
        if !model.caption.isEmpty { return model.caption }
        if let step = agent.entries.last(where: { $0.kind == .tool }) { return friendlyStep(step.text) }
        return agent.isBusy ? String(localized: "Working…") : String(localized: "Idle")
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            FrameHost(view: frameView)
            overlay
            HStack(spacing: 8) {
                Circle().fill(model.status == .live ? Color.green : Color.orange).frame(width: 7, height: 7)
                    .opacity(agent.isBusy ? 1 : 0.5)
                VStack(alignment: .leading, spacing: 1) {
                    Text(model.app).font(.caption.weight(.semibold))
                    Text(caption).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                Spacer(minLength: 6)
                Button { model.pinned.toggle() } label: { Image(systemName: model.pinned ? "pin.fill" : "pin") }.help("Keep open after the task ends")
                Button(action: takeOver) { Text("Take over").font(.caption.weight(.medium)) }.help("Stop the assistant and go to this app")
                Button { agent.cancel() } label: { Image(systemName: "stop.fill") }.help("Stop the assistant")
                Button(action: close) { Image(systemName: "xmark") }.help("Hide")
            }
            .buttonStyle(.borderless).controlSize(.small)
            .padding(.horizontal, 10).padding(.vertical, 8)
            .background(.regularMaterial)
        }
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.white.opacity(0.18)))
    }

    @ViewBuilder private var overlay: some View {
        switch model.status {
        case .needsPermission:
            message(symbol: "rectangle.dashed.badge.record", text: String(localized: "Allow Screen Recording to watch other apps."), button: String(localized: "Open Settings")) {
                NSWorkspace.shared.open(LiveViewController.settingsURL)
            }
        case .waiting:
            message(symbol: "hourglass", text: String(localized: "Waiting for \(model.app)…"), button: nil) {}
        case .notFound:
            message(symbol: "questionmark.square.dashed", text: String(localized: "No window of \(model.app) to show."), button: nil) {}
        default:
            EmptyView()
        }
    }

    private func message(symbol: String, text: String, button: String?, action: @escaping () -> Void) -> some View {
        VStack(spacing: 10) {
            Image(systemName: symbol).font(.system(size: 28, weight: .light)).foregroundStyle(.secondary)
            Text(text).font(.callout).multilineTextAlignment(.center).foregroundStyle(.secondary)
            if let button { Button(button, action: action).controlSize(.small) }
        }
        .padding(20).frame(maxWidth: .infinity, maxHeight: .infinity).padding(.bottom, 44)
        .background(Color.black.opacity(0.55))
        // The frame behind is black, so these colours must be the dark-mode ones even in a light system.
        .environment(\.colorScheme, .dark)
    }
}
