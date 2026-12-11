#if os(iOS)
import BrowserCore
import DesignSystem
import PerfSignposts
import SwiftUI

/// Report a summary: exactly what Plain gets, one reason, Send (docs/privacy.md, "Reporting a
/// summary"). A sheet over the summary with the sheets' pinned header (Cancel, the title, Send),
/// as Site Comments' report. Nothing leaves the phone before Send; the preview is the
/// confirmation. Once the server has it the sheet closes and the summary's row says Reported.
struct SummaryReportView: View {
    let report: AIReport
    let model: SummaryScreenModel
    /// The report's id, made when the sheet opens: a second Send after a lost answer is the same
    /// report, which the server stores once.
    @State private var id = UUID()
    @State private var reason: AIReportReason?
    @State private var isSending = false
    @State private var failed = false
    @Environment(\.dismiss) private var dismiss

    init(report: AIReport, model: SummaryScreenModel, id: UUID) {
        self.report = report
        self.model = model
        _id = State(initialValue: id)
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    sent
                } header: {
                    Text(String(localized: "What Plain gets"))
                } footer: {
                    Text(String(localized: "No account or device is sent. Reports are kept for 90 days."))
                }
                .paperRows()
                Section {
                    ForEach(AIReportReason.allCases) { item in
                        Button {
                            Signposts.signposter.emitEvent(Signposts.summaryReportChoice, "\(item.rawValue, privacy: .public)")
                            reason = item
                        } label: {
                            HStack {
                                Text(item.title).foregroundStyle(Style.ink)
                                Spacer(minLength: Spacing.s)
                                if reason == item {
                                    Image(systemName: "checkmark").font(.body.weight(.semibold)).foregroundStyle(Style.accent)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(reason == item ? .isSelected : [])
                        .accessibilityIdentifier("summaryReport.reason.\(item.rawValue)")
                    }
                } header: {
                    // Send stays dimmed until a reason is picked: the question says what to do.
                    Text(String(localized: "Why are you reporting this?"))
                } footer: {
                    Text(failed ? String(localized: "Couldn't send the report.") : String(localized: "Plain reads every report within 24 hours."))
                        .foregroundStyle(failed ? Style.ink : Style.inkSecondary)
                        .accessibilityIdentifier("summaryReport.footer")
                }
                .paperRows()
            }
            .paperSheet()
            .sheetTitle(String(localized: "Report")) {
                Button(String(localized: "Cancel")) {
                    Signposts.signposter.emitEvent(Signposts.summaryReportChoice, "cancel")
                    dismiss()
                }
                    .buttonStyle(SheetHeaderButtonStyle(alignment: .leading))
            } trailing: {
                if isSending {
                    ProgressView().controlSize(.small).accessibilityLabel(String(localized: "Sending"))
                } else {
                    Button(String(localized: "Send")) { send() }
                        .buttonStyle(SheetHeaderButtonStyle(font: .headline, alignment: .trailing))
                        .disabled(reason == nil)
                        .accessibilityIdentifier("summaryReport.send")
                }
            }
        }
        .tint(Style.accent)
        .interactiveDismissDisabled(isSending)
        .presentationSizing(.form)
        .accessibilityIdentifier("summaryReportSheet")
    }

    /// The fields as the server receives them.
    @ViewBuilder private var sent: some View {
        switch report.subject {
        case .page(let url):
            field(String(localized: "Page"), url ?? String(localized: "Not sent"), id: "page")
        case .search(let query, let sources):
            field(String(localized: "Search"), query, id: "query")
            if !sources.isEmpty {
                field(String(localized: "Sources"), sources.joined(separator: "\n"), id: "sources")
            }
        }
        field(String(localized: "Summary"), report.answer, id: "answer")
    }

    private func field(_ label: String, _ value: String, id: String) -> some View {
        VStack(alignment: .leading, spacing: Spacing.xxs) {
            Text(label).font(.footnote.weight(.semibold)).foregroundStyle(Style.inkSecondary)
            Text(value).font(.subheadline).foregroundStyle(Style.ink)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("summaryReport.\(id)")
    }

    private func send() {
        guard let reason, !isSending else { return }
        isSending = true
        failed = false
        Task {
            if await model.sendReport(report, id: id, reason: reason) {
                dismiss()
            } else {
                isSending = false
                failed = true
                Haptic.failed.play()
            }
        }
    }
}

extension AIReportReason {
    var title: String {
        switch self {
        case .wrong: String(localized: "Wrong or misleading")
        case .offensive: String(localized: "Offensive")
        case .harmful: String(localized: "Harmful or dangerous")
        case .other: String(localized: "Something else")
        }
    }
}
#endif
