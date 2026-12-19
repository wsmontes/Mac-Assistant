import AssistantCore
import SwiftUI

/// The independent checks: what each looked at, when, and what it found.
struct MonitorsView: View {
    private let mind = Mind.shared
    @Environment(Navigation.self) private var navigation
    @State private var checking = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                HStack(alignment: .top) {
                    PageHeader(title: "Monitors", subtitle: "Small checks that run on their own, each apart from the others, so one problem does not hide another.")
                    Spacer()
                    Button { checking = true; Task { await mind.checkNow(); checking = false } } label: {
                        if checking { ProgressView().controlSize(.small) } else { Text("Check Now") }
                    }
                    .disabled(checking)
                }
                if mind.findings.isEmpty {
                    Label(mind.reports.isEmpty ? String(localized: "The first check is on its way.") : String(localized: "Everything is in order."), systemImage: mind.reports.isEmpty ? "clock" : "checkmark.circle.fill")
                        .foregroundStyle(mind.reports.isEmpty ? Color.secondary : Color.green).frame(maxWidth: .infinity, alignment: .leading).surface()
                } else {
                    VStack(spacing: 10) { ForEach(mind.findings) { row($0) } }
                }
                VStack(spacing: 0) {
                    ForEach(mind.reports) { report in
                        HStack(spacing: 12) {
                            Circle().fill(color(report)).frame(width: 8, height: 8)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(report.name)
                                Text(report.failed ? String(localized: "Could not check: \(report.line)") : report.line).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                            }
                            Spacer()
                            Text(report.ran.formatted(.relative(presentation: .named))).font(.caption).foregroundStyle(.tertiary)
                        }
                        .padding(.vertical, 10).padding(.horizontal, 14).accessibilityElement(children: .combine)
                        if report.id != mind.reports.last?.id { Divider().padding(.leading, 34) }
                    }
                }
                .surface(padding: 0)
            }
            .frame(maxWidth: 760).frame(maxWidth: .infinity, alignment: .leading)
            .padding(Design.pagePadding)
        }
        .navigationTitle("Monitors")
    }

    private func color(_ report: MonitorReport) -> Color {
        if report.failed { return .secondary }
        if report.findings.contains(where: { $0.severity == .problem }) { return .red }
        return report.findings.contains { $0.severity == .warning } ? .orange : .green
    }

    private func row(_ finding: Finding) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: finding.severity == .note ? "info.circle" : "exclamationmark.triangle.fill")
                .foregroundStyle(finding.severity == .problem ? Color.red : finding.severity == .warning ? .orange : .secondary)
            VStack(alignment: .leading, spacing: 3) {
                Text(finding.title).font(.body.weight(.medium))
                if !finding.detail.isEmpty { Text(finding.detail).font(.callout).foregroundStyle(.secondary).textSelection(.enabled).lineLimit(4) }
            }
            Spacer()
            if let repair = finding.repair {
                Button("Solve") { if AppModel.companion.tasks.start(repair) == nil, let number = AppModel.companion.tasks.tasks.last?.number { navigation.selection = .task(number) } }
                    .help("Have the assistant look into it in the background")
            }
        }
        .surface()
    }
}
