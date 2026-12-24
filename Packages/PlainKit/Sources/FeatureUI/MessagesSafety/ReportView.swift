#if os(iOS)
import BrowserCore
import DesignSystem
import Messages
import MessagesCore
import SwiftUI

/// Report: why, exactly which messages go to Plain, an optional note, and Block with it
/// (docs/messages-moderation.md §5; placement §5: "These messages are sent to Plain."). The
/// preview is the confirmation: nothing goes until Send.
struct ReportView: View {
    @Bindable var model: ReportModel
    let onClose: () -> Void
    @FocusState private var noteFocused: Bool
    @State private var noteHeight: CGFloat = 0
    /// The context messages are listed in full on a tap: the reported ones first, so the sheet
    /// opens on what was long-pressed.
    @State private var showsContext = false
    /// Flips once when the answer lands, for its symbol's one bounce (never under Reduce Motion).
    @State private var landed = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver

    var body: some View {
        NavigationStack {
            Group {
                switch model.phase {
                case .loading: Color.clear
                case .loadFailed:
                    ReadFailedView(message: String(localized: "Couldn't load the messages."), systemImage: "flag") {
                        await model.load()
                    }
                case .empty: empty
                case .done(let queued): done(queued: queued)
                default: form
                }
            }
            // Under Reduce Motion the rows take their places at once inside a crossfade.
            .crossfadesUnderReduceMotion(showsContext)
            .paperSheet()
            .sheetTitle(String(localized: "Report")) {
                Button(String(localized: "Cancel")) { onClose() }
                    .buttonStyle(SheetHeaderButtonStyle(alignment: .leading))
                    .opacity(isDone ? 0 : 1)
                    .disabled(isDone || model.phase == .sending)
            } trailing: {
                if model.phase == .sending {
                    ProgressView().frame(maxWidth: .infinity, alignment: .trailing)
                } else if !isDone, model.phase != .empty, model.phase != .loadFailed {
                    Button(String(localized: "Send")) { Task { await model.send() } }
                        .buttonStyle(SheetHeaderButtonStyle(font: .headline, alignment: .trailing))
                        .disabled(!model.canSend)
                        .accessibilityIdentifier("report.send")
                }
            }
        }
        .tint(Style.accent)
        .interactiveDismissDisabled(model.phase == .sending)
        .task { await model.load() }
        .onChange(of: model.hiddenNow) { _, _ in model.dropHidden() }
        .task(id: model.phase) {
            guard isDone else { return }
            AccessibilityNotification.Announcement(doneMessage).post()
            // A block that failed with the report keeps the sheet up, with Block again; under
            // VoiceOver the answer stays until Done, so it is heard in full.
            guard !model.blockFailed, !voiceOver else { return }
            try? await Task.sleep(for: FixedChoices.messagesReportDoneHold)
            onClose()
        }
        .accessibilityIdentifier("reportSheet")
    }

    private var isDone: Bool { if case .done = model.phase { true } else { false } }

    private var doneMessage: String {
        if case .done(let queued) = model.phase, queued { return String(localized: "The report sends when you're back online.") }
        return String(localized: "Report sent. Thank you.")
    }

    /// Nearby messages opening: the reflow, or nothing under Reduce Motion, where the sheet
    /// crossfades instead (`crossfadesUnderReduceMotion`).
    private var motion: Animation? { reduceMotion ? nil : Motion.reflow }

    private var form: some View {
        ScrollViewReader { scroll in
            List {
                Group {
                    Section {
                        // A person from People Nearby: what their row showed always goes.
                        if let profile = model.profile {
                            ReportProfileRow(profile: profile)
                        }
                        ForEach(showsContext ? model.sent : model.sent.filter { model.selection.isChosen($0.id) }) { message in
                            ReportMessageRow(message: message, isChosen: model.selection.isChosen(message.id)) {
                                model.toggle(message.id)
                            }
                        }
                        let context = model.selection.context.count
                        if context > 0 {
                            Button {
                                withAnimation(motion) { showsContext.toggle() }
                            } label: {
                                HStack {
                                    // What goes with the report, said as what it is: the messages next to the
                                    // ones picked, so Plain sees what led up to them.
                                    Text(showsContext ? String(localized: "Hide Nearby Messages") : String(localized: "Show Nearby Messages"))
                                        .foregroundStyle(Style.accent)
                                    Spacer(minLength: Spacing.s)
                                    Image(glyph: .expand)
                                        .font(.footnote.weight(.semibold))
                                        .foregroundStyle(Style.inkSecondary)
                                        .rotationEffect(.degrees(showsContext ? 180 : 0))
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityValue(showsContext ? String(localized: "Shown") : String(localized: "Hidden"))
                            .accessibilityIdentifier("report.context")
                        }
                    } header: {
                        Text(String(localized: "What Plain gets"))
                    } footer: {
                        // Said before Send: what leaves the conversation, in numbers. A profile
                        // alone needs no count: the row above is all that goes.
                        if !model.selection.chosen.isEmpty {
                            Text(sentLine).foregroundStyle(Style.inkSecondary)
                        }
                    }

                    Section {
                        ForEach(ReportCategory.allCases) { item in
                            Button { model.category = item } label: {
                                HStack {
                                    Text(item.title).foregroundStyle(Style.ink)
                                    Spacer(minLength: Spacing.s)
                                    if model.category == item {
                                        Image(systemName: "checkmark").font(.body.weight(.semibold)).foregroundStyle(Style.accent)
                                    }
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(model.category == item ? .isSelected : [])
                            .accessibilityIdentifier("report.category.\(item.rawValue)")
                        }
                    } header: {
                        // Send stays dimmed until a reason is picked: the question says what to do.
                        Text(String(localized: "Why are you reporting this?"))
                    }

                    Section {
                        TextField(text: $model.note, prompt: Text(String(localized: "Add a note (optional)")).foregroundStyle(Style.inkSecondary), axis: .vertical) {
                            Text(String(localized: "Note"))
                        }
                            .lineLimit(2...4)
                            .focused($noteFocused)
                            .onChange(of: model.note) { _, text in
                                if text.unicodeScalars.count > FixedChoices.messagesReportNoteScalars {
                                    model.note = String(String.UnicodeScalarView(text.unicodeScalars.prefix(FixedChoices.messagesReportNoteScalars)))
                                }
                            }
                            .accessibilityIdentifier("report.note")
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { noteHeight = $0 }
                            // The note, and Block under it, above the keyboard (it rose over them on
                            // the iPhone SE).
                            .revealsAboveKeyboard(ReportField.note, in: scroll, when: noteFocused, growth: noteHeight)
                    }
                    // On the section: the row inside it was no target the list scrolled to.
                    .id(ReportField.note)

                    if let person = model.person, !person.isBlocked {
                        Section {
                            if model.phase == .limited {
                                blockButton(person)
                            } else {
                                Toggle(String(localized: "Block \(person.atHandle)"), isOn: $model.alsoBlock)
                                    .tint(Style.accent)
                                    .accessibilityIdentifier("report.alsoBlock")
                            }
                        } footer: {
                            footer
                        }
                    } else {
                        Section {} footer: { footer }
                    }
                }
                .paperRows()
            }
            .paperListSpacing()
            .scrollDismissesKeyboard(.interactively)
        }
    }

    private enum ReportField: Hashable { case note }

    /// "Plain gets this message and 10 nearby ones, so it can see what happened." The nearby
    /// ones go whether or not they are shown; a tap on one reports it too.
    /// Whole sentences, one per case, so each translates as a sentence.
    private var sentLine: String {
        let chosen = model.selection.chosen.count, nearby = model.selection.context.count
        switch (chosen == 1, nearby) {
        case (true, 0): return String(localized: "Plain gets this message, so it can see what happened.")
        case (false, 0): return String(localized: "Plain gets these \(chosen) messages, so it can see what happened.")
        case (true, 1): return String(localized: "Plain gets this message and 1 message near it, so it can see what happened. Tap a nearby message to report it too.")
        case (true, _): return String(localized: "Plain gets this message and \(nearby) messages near it, so it can see what happened. Tap a nearby message to report it too.")
        case (false, 1): return String(localized: "Plain gets these \(chosen) messages and 1 message near them, so it can see what happened. Tap a nearby message to report it too.")
        case (false, _): return String(localized: "Plain gets these \(chosen) messages and \(nearby) messages near them, so it can see what happened. Tap a nearby message to report it too.")
        }
    }

    @ViewBuilder private var footer: some View {
        switch model.phase {
        case .limited where model.blocked:
            // The block asked with the report went through; only the report waits for tomorrow.
            Text(String(localized: "You can send more reports tomorrow. \(model.person?.atHandle ?? "") is blocked.")).foregroundStyle(Style.ink)
        case .limited where model.blockFailed:
            // Both outcomes: the report waits for tomorrow, and the block asked with it failed
            // (Block above tries again).
            Text(String(localized: "You can send more reports tomorrow. Couldn't block \(model.person?.atHandle ?? "").")).foregroundStyle(Style.ink)
        case .limited:
            Text(MessagesLimit.reports.message(retryAfter: 0)).foregroundStyle(Style.ink)
        case .failed:
            Text(String(localized: "Couldn't send the report.")).foregroundStyle(Style.ink)
        case _ where model.blockFailed:
            Text(blockFailedText).foregroundStyle(Style.ink)
        default:
            Text(String(localized: "Plain reads every report within 24 hours.")).foregroundStyle(Style.inkSecondary)
        }
    }

    private func blockButton(_ person: Friend) -> some View {
        Button(role: .destructive, action: blockFromSheet) {
            Text(String(localized: "Block \(person.atHandle)")).foregroundStyle(Style.destructive)
        }
        .disabled(model.blocked || isBlocking)
        .accessibilityIdentifier("report.block")
    }

    @State private var isBlocking = false

    private var blockFailedText: String {
        String(localized: "Couldn't block \(model.person?.atHandle ?? "").")
    }

    private func blockFromSheet() {
        guard !isBlocking else { return }
        isBlocking = true
        Task {
            if await model.block() { onClose() }
            isBlocking = false
        }
    }

    /// No message from them can go: say so, and offer Block.
    private var empty: some View {
        VStack(spacing: Spacing.l) {
            Spacer()
            PaperEmptyState(message: String(localized: "No messages to report."), systemImage: "flag")
                .fixedSize(horizontal: false, vertical: true)
            if let person = model.person, !person.isBlocked {
                Button(role: .destructive, action: blockFromSheet) {
                    Text(String(localized: "Block \(person.atHandle)")).font(.headline).foregroundStyle(Style.destructive)
                }
                .buttonStyle(.bordered)
                .tint(Style.destructive)
                .disabled(model.blocked || isBlocking)
                .accessibilityIdentifier("report.block")
                if model.blockFailed {
                    Text(blockFailedText).font(.footnote).foregroundStyle(Style.ink)
                }
            }
            Spacer()
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    /// The answer, held a moment before the sheet closes: a check that lands, or a clock when the
    /// report waits for the network.
    private func done(queued: Bool) -> some View {
        VStack(spacing: Spacing.m) {
            Image(systemName: queued ? "clock" : "checkmark.circle.fill")
                .font(.system(size: 44, weight: .regular))
                .foregroundStyle(queued ? Style.inkSecondary : Style.accent)
                .symbolEffect(.bounce, value: landed)
                .accessibilityHidden(true)
                .onAppear { if !reduceMotion { landed = true } }
            Text(queued ? String(localized: "The report sends when you're back online.") : String(localized: "Report sent. Thank you."))
                .font(.headline)
                .foregroundStyle(Style.ink)
            if voiceOver, !model.blockFailed {
                Button(String(localized: "Done")) { onClose() }
                    .buttonStyle(.bordered)
                    .tint(Style.ink)
                    .padding(.top, Spacing.xs)
            }
            if model.blocked, let person = model.person {
                Text(String(localized: "\(person.atHandle) is blocked.")).font(.subheadline).foregroundStyle(Style.inkSecondary)
            } else if model.blockFailed, let person = model.person {
                Text(String(localized: "Couldn't block \(person.atHandle).")).font(.subheadline).foregroundStyle(Style.ink)
                HStack(spacing: Spacing.m) {
                    Button(String(localized: "Done")) { onClose() }
                        .buttonStyle(.bordered)
                        .tint(Style.ink)
                    Button(String(localized: "Block"), action: blockFromSheet)
                        .buttonStyle(.bordered)
                        .tint(Style.destructive)
                        .disabled(isBlocking)
                        .accessibilityIdentifier("report.blockAgain")
                }
                .padding(.top, Spacing.xs)
            }
        }
        .multilineTextAlignment(.center)
        .padding(.horizontal, Spacing.xl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("report.done")
        .transition(reduceMotion ? .opacity : .scale(scale: 0.96).combined(with: .opacity))
    }
}

/// A person as their People Nearby row showed them: their username and name, always reported
/// (report-gaps). Not a choice: it is what the report is about.
private struct ReportProfileRow: View {
    let profile: ReportedProfile

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.s) {
            Image(glyph: .checked)
                .foregroundStyle(Style.accent)
                .font(.body)
            VStack(alignment: .leading, spacing: Spacing.xxs) {
                Text(verbatim: "@\(profile.handle)").font(.footnote.weight(.semibold)).foregroundStyle(Style.ink)
                if !profile.name.isEmpty {
                    Text(verbatim: profile.name)
                        .font(.subheadline)
                        .foregroundStyle(Style.ink)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
        .accessibilityValue(String(localized: "Reported"))
        .accessibilityAddTraits(.isSelected)
        .accessibilityIdentifier("report.profile")
    }
}

/// One message in the preview: a filled check when chosen (the reporter's evidence), an empty
/// ring when it goes as context. A tap chooses it too.
private struct ReportMessageRow: View {
    let message: MessageItem
    let isChosen: Bool
    let toggle: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: toggle) {
            HStack(alignment: .firstTextBaseline, spacing: Spacing.s) {
                // Picked or not, as every list of choices shows it (docs/ui-motion.md §2.1).
                Image(glyph: isChosen ? .checked : .unchecked)
                    .foregroundStyle(isChosen ? Style.accent : Style.inkSecondary)
                    .font(.body)
                    .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
                VStack(alignment: .leading, spacing: Spacing.xxs) {
                    HStack(spacing: Spacing.xs) {
                        Text(message.sender.person.atHandle).font(.footnote.weight(.semibold)).foregroundStyle(Style.ink)
                        Text(message.sentAt, format: .dateTime.month(.abbreviated).day().hour().minute())
                            .font(.footnote).foregroundStyle(Style.inkSecondary)
                    }
                    // Everything that goes, in full: the text, a card's text fields, and the
                    // earlier versions of an edited message (each edit is an item of its own).
                    Text(message.reportFullText)
                        .font(.subheadline)
                        .foregroundStyle(isChosen ? Style.ink : Style.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if !message.editHistory.isEmpty {
                        Text(String(localized: "Edited. Before: \(message.editHistory.joined(separator: " · "))"))
                            .font(.footnote)
                            .foregroundStyle(Style.inkSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityValue(isChosen ? String(localized: "Reported") : String(localized: "Included as context"))
        .accessibilityHint(isChosen ? "" : String(localized: "Reports this message too."))
        .accessibilityAddTraits(isChosen ? .isSelected : [])
        .accessibilityIdentifier("report.message")
    }
}
#endif
