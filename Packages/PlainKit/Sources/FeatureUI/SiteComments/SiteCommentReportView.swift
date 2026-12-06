#if os(iOS)
import BrowserCore
import DesignSystem
import SwiftUI

/// Report a comment: what is being sent, one category, an optional note, Send. A sheet over the
/// thread with the sheets' pinned header (Cancel, the title, Send). Once the server accepts the
/// report the sheet closes and the comment leaves the reporter's view.
struct SiteCommentReportView: View {
    let comment: SiteComment
    let model: SiteCommentsModel
    @State private var category: SiteCommentReportCategory?
    @State private var note = ""
    @State private var isSending = false
    @State private var failed = false
    @FocusState private var noteFocused: Bool
    @State private var noteHeight: CGFloat = 0
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        NavigationStack {
            ScrollViewReader { scroll in
                List {
                    // What Plain will read: the comment, as it is now.
                    Section {
                        VStack(alignment: .leading, spacing: Spacing.xxs) {
                            Text("@\(comment.handle ?? "")").font(.footnote.weight(.semibold))
                            // In full: what is reported is checked before Send.
                            Text(comment.body).font(.subheadline)
                        }
                        .accessibilityElement(children: .combine)
                    }
                    .paperRows()
                    Section {
                        ForEach(SiteCommentReportCategory.allCases) { item in
                            Button { category = item } label: {
                                HStack {
                                    Text(item.title).foregroundStyle(Style.ink)
                                    Spacer(minLength: Spacing.s)
                                    if category == item {
                                        Image(systemName: "checkmark").font(.body.weight(.semibold)).foregroundStyle(Style.accent)
                                    }
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(category == item ? .isSelected : [])
                        }
                    } header: {
                        // Send stays dimmed until a reason is picked: the question says what to do.
                        Text(String(localized: "Why are you reporting this?"))
                    }
                    .paperRows()
                    Section {
                        TextField(String(localized: "Add a note (optional)"), text: $note, axis: .vertical)
                            .lineLimit(2...4)
                            .onChange(of: note) { _, text in
                                if text.unicodeScalars.count > FixedChoices.commentNoteLimit {
                                    note = String(String.UnicodeScalarView(text.unicodeScalars.prefix(FixedChoices.commentNoteLimit)))
                                }
                            }
                            .accessibilityIdentifier("siteCommentReport.note")
                            .focused($noteFocused)
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { noteHeight = $0 }
                            // The note and its line under it above the keyboard.
                            .id(NoteField.note)
                            .revealsAboveKeyboard(NoteField.note, in: scroll, when: noteFocused, growth: noteHeight)
                    } footer: {
                        Text(failed ? String(localized: "Couldn't send the report.") : String(localized: "Plain reads every report within 24 hours."))
                            .foregroundStyle(failed ? Style.ink : Style.inkSecondary)
                    }
                    .paperRows()
                }
                .paperSheet()
                .sheetTitle(String(localized: "Report")) {
                    Button(String(localized: "Cancel")) { dismiss() }
                        .buttonStyle(SheetHeaderButtonStyle(alignment: .leading))
                } trailing: {
                    Button(String(localized: "Send")) { send() }
                        .buttonStyle(SheetHeaderButtonStyle(font: .headline, alignment: .trailing))
                        .disabled(category == nil || isSending)
                        .accessibilityIdentifier("siteCommentReport.send")
                }
            }
        }
        .tint(Style.accent)
        .presentationSizing(.form)
        .accessibilityIdentifier("siteCommentReportSheet")
    }

    private enum NoteField: Hashable { case note }

    private func send() {
        guard let category, !isSending else { return }
        isSending = true
        failed = false
        Task {
            // On success the model closes this sheet and the comment collapses out of view.
            if await !model.sendReport(comment, category: category, note: note) {
                isSending = false
                failed = true
            }
        }
    }
}
#endif
