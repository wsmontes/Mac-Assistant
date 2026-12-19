import SwiftUI
import AssistantCore

struct JobRow: View {
    let job: TranscriptionJob

    var body: some View {
        HStack(spacing: 10) {
            statusIcon.frame(width: 18, height: 18)
            VStack(alignment: .leading, spacing: 1) {
                Text(job.title).lineLimit(1).truncationMode(.middle)
                Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var statusIcon: some View {
        switch job.state {
        case .queued:
            Image(systemName: "clock").foregroundStyle(.secondary)
        case .running:
            ProgressView().controlSize(.small)
        case .finished:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .failed:
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        }
    }

    private var subtitle: String {
        switch job.state {
        case .queued: String(localized: "Waiting")
        case .running: String(localized: "Transcribing with \(job.engineName)…")
        case .finished:
            [job.engineName, job.elapsed.map { String(format: "%.1f s", $0) }].compactMap { $0 }.joined(separator: " · ")
        case .failed(let message): message
        }
    }
}
