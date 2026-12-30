#if os(iOS)
import BrowserCore
import DesignSystem
import Messages
import PerfSignposts
import SwiftUI

/// Notices (docs/ui-reference.md, "Notices"): what Plain did on this account. An entry is drawn once
/// the server agreed it was shown (`NoticesCenter.acknowledge`).
struct NoticesView: View {
    @Bindable var center: NoticesCenter
    let environment: PassportEnvironment
    var onEmpty: () -> Void = {}

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// This window is in front: on an iPad, another window can keep Plain active while this one is behind,
    /// where nothing is seen. Read from this window's scene: presented hosting controllers do not get a
    /// dependable `scenePhase`.
    @State private var front = false
    @State private var showsWait = false
    /// Placeholders on screen in this list: they ask for their acknowledgment only while this
    /// window is in front, and again when it comes back.
    @State private var placeholders: Set<String> = []
    /// Rows on screen in this list: they count as seen (`rowAppeared`) only while this window is in front.
    @State private var rows: Set<String> = []
    @State private var screen = UUID()

    var body: some View {
        List {
            if let line = center.line {
                Section {
                    HStack(spacing: Spacing.s) {
                        Text(line == .offline ? NoticeWording.offline : NoticeWording.couldNotLoad)
                            .foregroundStyle(Style.ink)
                        Spacer()
                        Button(NoticeWording.tryAgain) { Task { await reload() } }
                            .foregroundStyle(Style.accent)
                            .accessibilityIdentifier("notices.tryAgain")
                    }
                    .accessibilityIdentifier("notices.line")
                }
                .paperRows()
                .transition(.opacity)
            }
            ForEach(center.notices) { notice in
                Section {
                    if center.isDrawable(notice) {
                        NoticeEntryView(notice: notice, center: center, environment: environment)
                            .transition(arrival)
                            // Drawn, at each revision it shows: a toast for it would tell it twice.
                            .task(id: front ? notice.key : nil) { if front { center.told([notice.key]) } }
                            .onAppear {
                                if rows.insert(notice.id).inserted, front { center.rowAppeared(notice.id) }
                            }
                            .onDisappear {
                                if rows.remove(notice.id) != nil, front { center.rowDisappeared(notice.id) }
                            }
                    } else {
                        // A quiet placeholder until the server agrees it was shown.
                        PendingNoticeRow()
                            .onAppear {
                                placeholders.insert(notice.id)
                                if front { center.entryAppeared(notice) }
                            }
                            .onDisappear {
                                placeholders.remove(notice.id)
                                center.entryDisappeared(notice.id, on: screen)
                            }
                            .transition(.opacity)
                    }
                }
                .paperRows()
            }
            if center.next != nil {
                Section {
                    if center.pageFailed {
                        Button(NoticeWording.tryAgain) { Task { await center.loadMore() } }
                            .foregroundStyle(Style.accent)
                            .frame(maxWidth: .infinity, minHeight: Metrics.tapTarget)
                            .accessibilityIdentifier("notices.moreTryAgain")
                    } else {
                        ProgressView()
                            .frame(maxWidth: .infinity)
                            // Again for each read of the list: a page asked of a list since replaced is dropped.
                            .task(id: PageAsk(list: center.pagesOf, cursor: center.next)) { await center.loadMore() }
                    }
                }
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            }
        }
        .overlay {
            // Nothing for a moment, then the wait: most answers come first.
            if center.notices.isEmpty, center.line == nil, showsWait {
                ProgressView().transition(.opacity)
            }
        }
        // Under Reduce Motion rows take their places at once and the list crossfades
        // (`crossfadesUnderReduceMotion` below): a crossfade curve on these would still slide the rows.
        .animation(reduceMotion ? nil : Motion.content, value: center.shown.map(\.key))
        .animation(reduceMotion ? nil : Motion.content, value: center.notices.map(\.key))
        .animation(reduceMotion ? nil : Motion.reveal, value: layout)
        .onChange(of: center.availability) { _, now in if now != .available { onEmpty() } }
        .onChange(of: center.notices.isEmpty) { _, empty in if empty, center.line == nil, !center.isWorking { onEmpty() } }
        .onDisappear { center.screenClosed(screen) }
        .readsSceneFront($front)
        .onChange(of: front) { _, now in
            for id in rows.sorted() {
                if now { center.rowAppeared(id) } else { center.rowDisappeared(id) }
            }
            for id in placeholders.sorted() {
                if now {
                    if let notice = center.notice(id), !center.isDrawable(notice) { center.entryAppeared(notice) }
                } else {
                    center.entryDisappeared(id, on: screen)
                }
            }
        }
        .environment(\.noticesScreen, screen)
        .animation(reduceMotion ? nil : Motion.quick, value: center.line)
        .animation(reduceMotion ? nil : Motion.quick, value: tail)
        .crossfadesUnderReduceMotion(
            "\(center.shown.map(\.key))|\(center.notices.map(\.key))|\(layout)|\(String(describing: center.line))|\(tail)"
        )
        // On the list itself: put after the header, it would name the header's Back too.
        .accessibilityIdentifier("notices")
        .paperList()
        .sheetTitle(NoticeWording.title)
        .navigationTitle(NoticeWording.title)
        .task {
            let interval = Signposts.signposter.beginInterval(Signposts.noticesOpen)
            let wait = Task {
                try? await Task.sleep(for: .milliseconds(500))
                if !Task.isCancelled { showsWait = true }
            }
            await center.refresh()
            // The rows on screen ask for their acknowledgment as they appear.
            try? await Task.sleep(for: .milliseconds(100))
            await center.settled()
            wait.cancel()
            showsWait = false
            Signposts.signposter.endInterval(Signposts.noticesOpen, interval)
            if center.availability == .unavailable || (center.notices.isEmpty && center.line == nil) { onEmpty() }
        }
    }

    private var tail: String { "\(showsWait)|\(center.next != nil)|\(center.pageFailed)" }

    private var layout: [String] {
        center.notices.map {
            "\($0.id)|\(NoticeRules.standing($0))|\(NoticeRules.showsBanStopsLine($0))|\(NoticeRules.showsRuleLine($0))|\(NoticeRules.showsDeletedLine($0))|\(NoticeRules.showsReversalLine($0))|\(String(describing: center.appeals[$0.id]))"
        }
    }

    /// How an entry comes in once acknowledged; under Reduce Motion it only fades.
    private var arrival: AnyTransition {
        reduceMotion ? .opacity : .opacity.combined(with: .offset(y: Motion.rowRise))
    }

    private func reload() async {
        await center.refresh(force: true)
        await center.retryOnScreen()
        if center.availability == .unavailable || (center.notices.isEmpty && center.line == nil) { onEmpty() }
    }
}

struct PendingNoticeRow: View {
    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            Text("Comment Removed").font(.headline)
            Text(verbatim: "example.com").font(.subheadline)
        }
        .redacted(reason: .placeholder)
        .foregroundStyle(Style.inkSecondary)
        .padding(.vertical, Spacing.xs)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("Loading"))
        .accessibilityIdentifier("notice.pending")
    }
}

struct NoticeEntryView: View {
    let notice: ModerationNotice
    @Bindable var center: NoticesCenter
    let environment: PassportEnvironment

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var expanded = false
    @State private var shownHeight: CGFloat = 0
    @State private var fullHeight: CGFloat = 0
    private var canExpand: Bool { expanded || fullHeight > shownHeight + 1 }

    var body: some View {
        // From the first accessibility size the date goes under the title (docs/ui-reference.md):
        // beside it the title would be cut to a word.
        let stacked = typeSize.isAccessibilitySize
        let header = stacked
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: Spacing.xs))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: Spacing.s))
        VStack(alignment: .leading, spacing: Spacing.s) {
            header {
                HStack(spacing: Spacing.xs) {
                    Text(NoticeWording.entryTitle(notice))
                        .font(.headline)
                        .foregroundStyle(Style.ink)
                    if notice.state == .reversed {
                        Image(glyph: .reversed).font(.subheadline).foregroundStyle(Style.accent).accessibilityHidden(true)
                    }
                }
                if !stacked { Spacer(minLength: Spacing.s) }
                Text(NoticeWording.date(NoticeWording.day(of: notice)))
                    .font(.subheadline)
                    .foregroundStyle(Style.inkSecondary)
                    .monospacedDigit()
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier("notice.title")

            if notice.isUnderstood {
                details
            }
            NoticeStandingView(notice: notice, center: center, environment: environment)
        }
        .padding(.vertical, Spacing.xs)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("notice.\(notice.id)")
    }

    private func toggleText() {
        Signposts.signposter.emitEvent(Signposts.noticesQuote)
        withAnimation(reduceMotion ? nil : Motion.reveal) { expanded.toggle() }
    }

    @ViewBuilder private var details: some View {
        if let host = notice.host {
            Text(host)
                .font(.subheadline)
                .foregroundStyle(Style.inkSecondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        if let text = notice.text, !text.isEmpty {
            // Clipped to six lines; a tap shows them whole. Only words that do not fit take the tap and the Show
            // All action.
            Text(verbatim: "“\(text)”")
                .font(.body)
                .foregroundStyle(Style.ink)
                .lineLimit(expanded ? nil : FixedChoices.noticesTextLines)
                .fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { shownHeight = $0 }
                .background {
                    Text(verbatim: "“\(text)”")
                        .font(.body)
                        .fixedSize(horizontal: false, vertical: true)
                        .hidden()
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { fullHeight = $0 }
                        .accessibilityHidden(true)
                }
                .contentShape(Rectangle())
                .gesture(TapGesture().onEnded { toggleText() }, including: canExpand ? .all : .none)
                .accessibilityLabel(text)
                .accessibilityActions {
                    if canExpand {
                        Button(expanded ? "Show Less" : "Show All") { toggleText() }
                    }
                }
                .crossfadesUnderReduceMotion(expanded)
                .accessibilityIdentifier("notice.text")
        }
        if NoticeRules.showsBanStopsLine(notice) {
            Text(NoticeWording.banStops).font(.subheadline).foregroundStyle(Style.ink)
        }
        if NoticeRules.showsRuleLine(notice), let rule = NoticeWording.rule(notice.rule) {
            RuleLine(rule: notice.kind == .ban ? NoticeWording.banRule(rule, basis: notice.basis) : rule, terms: environment.termsURL)
        }
        if let decided = NoticeWording.decided(notice) {
            Text(decided).font(.footnote).foregroundStyle(Style.inkSecondary)
        }
    }
}

struct RuleLine: View {
    let rule: String
    let terms: URL

    var body: some View {
        // One line where it fits; at the largest sizes Rules goes under the rule, never squeezed beside a
        // wrapped name.
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Spacing.xs) {
                Text(rule).foregroundStyle(Style.ink).fixedSize()
                Text(verbatim: "·").foregroundStyle(Style.inkSecondary).accessibilityHidden(true)
                rules
            }
            VStack(alignment: .leading, spacing: Spacing.xs) {
                Text(rule).foregroundStyle(Style.ink)
                rules
            }
        }
        .font(.subheadline)
    }

    private var rules: some View {
        Link(destination: terms) { Text(NoticeWording.rules).modifier(LinkReach()) }
            .foregroundStyle(Style.accent)
            .accessibilityIdentifier("notice.rules")
    }
}

/// Where an entry stands, and its one action: Appeal, an appeal waiting with its date, or its answer
/// and the support line. No entry is a dead end.
struct NoticeStandingView: View {
    let notice: ModerationNotice
    @Bindable var center: NoticesCenter
    let environment: PassportEnvironment

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            switch NoticeRules.standing(notice) {
            case .canAppeal(let until):
                NoticeAppealArea(notice: notice, center: center, until: until, opener: NoticeWording.appeal)
            case .waiting(let since):
                WaitingLine(since: since, justSent: center.justSent.contains(notice.id)) { center.settledSent(notice.id) }
            case .answered(let appeal):
                VStack(alignment: .leading, spacing: Spacing.xs) {
                    Text(NoticeWording.kept).font(.subheadline).foregroundStyle(Style.ink)
                        // On the line, not the stack: a stack's identifier would name its link too.
                        .accessibilityIdentifier("notice.answered")
                    if let line = NoticeWording.answer(appeal.answer) {
                        Text(line).font(.subheadline).foregroundStyle(Style.ink)
                    }
                    if let note = appeal.note, !note.isEmpty {
                        Text(verbatim: "“\(note)”").font(.subheadline).foregroundStyle(Style.inkSecondary)
                            .accessibilityIdentifier("notice.note")
                    }
                    if NoticeRules.showsDeletedLine(notice) {
                        Text(NoticeWording.deletedByYou).font(.subheadline).foregroundStyle(Style.inkSecondary)
                    }
                    SupportLink(url: environment.supportURL)
                }
            case .reversed(let restored):
                let showsLine = NoticeRules.showsReversalLine(notice)
                let hasNote = notice.appeal?.note?.isEmpty == false
                let showsSupport = notice.kind != .ban && !restored
                if showsLine || hasNote || showsSupport {
                    VStack(alignment: .leading, spacing: Spacing.xs) {
                        if showsLine {
                            if notice.kind == .ban {
                                Text(NoticeWording.accountOpen).font(.subheadline).foregroundStyle(Style.ink)
                            } else {
                                Text(NoticeWording.commentBack).font(.subheadline).foregroundStyle(Style.ink)
                                    .accessibilityIdentifier("notice.back")
                            }
                        }
                        if let note = notice.appeal?.note, !note.isEmpty {
                            Text(verbatim: "“\(note)”").font(.subheadline).foregroundStyle(Style.inkSecondary)
                                .accessibilityIdentifier("notice.note")
                        }
                        if showsSupport {
                            SupportLink(url: environment.supportURL)
                        }
                    }
                }
            case .reviewed:
                VStack(alignment: .leading, spacing: Spacing.xs) {
                    if let outcome = NoticeWording.outcome(notice.outcome) {
                        Text(outcome).font(.subheadline).foregroundStyle(Style.ink)
                    }
                    SupportLink(url: environment.supportURL)
                }
            case .support:
                VStack(alignment: .leading, spacing: Spacing.xs) {
                    if NoticeRules.showsDeletedLine(notice) {
                        Text(NoticeWording.deletedByYou).font(.subheadline).foregroundStyle(Style.inkSecondary)
                    }
                    SupportLink(url: environment.supportURL)
                }
            }
        }
        // Under Reduce Motion the screen it sits in crossfades instead.
        .animation(reduceMotion ? nil : Motion.reveal, value: NoticeRules.standing(notice))
        .animation(reduceMotion ? nil : Motion.reveal, value: NoticeRules.showsDeletedLine(notice))
        .animation(reduceMotion ? nil : Motion.reveal, value: NoticeRules.showsReversalLine(notice))
    }
}

struct SupportLink: View {
    let url: URL

    var body: some View {
        Link(destination: url) { Text(NoticeWording.support(url)).modifier(LinkReach()) }
            .font(.footnote)
            .foregroundStyle(Style.accent)
            .accessibilityIdentifier("notice.support")
    }
}

/// A one-line link's tap target: at least 44 pt tall (`Metrics.tapTarget`) at the default text size,
/// the margin taken back from the layout so nothing around it moves. A footnote line is about 16 pt:
/// 14 pt each side makes 44.
struct LinkReach: ViewModifier {
    private static let margin: CGFloat = 14

    func body(content: Content) -> some View {
        content
            .padding(.vertical, Self.margin)
            .contentShape(Rectangle())
            .padding(.vertical, -Self.margin)
    }
}

struct WaitingLine: View {
    let since: Date
    let justSent: Bool
    var settled: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var bounce = 0

    var body: some View {
        Label {
            Text(NoticeWording.appealSent(since)).foregroundStyle(Style.ink)
        } icon: {
            Image(glyph: .waiting)
                .foregroundStyle(Style.inkSecondary)
                .symbolEffect(.bounce, value: bounce)
        }
        .font(.subheadline)
        .accessibilityIdentifier("notice.waiting")
        .onAppear {
            guard justSent else { return }
            Haptic.success.play()
            if !reduceMotion { bounce += 1 }
            UIAccessibility.post(notification: .announcement, argument: NoticeWording.appealSent(since))
            settled()
        }
    }
}

/// The Appeal button and, once tapped, the field under it. The button turns into Cancel where it stood,
/// so nothing moves under the thumb.
struct NoticeAppealArea: View {
    let notice: ModerationNotice
    @Bindable var center: NoticesCenter
    let until: Date?
    let opener: String
    var centered = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.noticesScreen) private var screen
    @FocusState private var focused: Bool

    private var state: NoticesCenter.AppealState? { center.appeals[notice.id] }
    private var isOpen: Bool { state != nil }

    var body: some View {
        VStack(alignment: centered ? .center : .leading, spacing: Spacing.s) {
            HStack(alignment: .firstTextBaseline, spacing: Spacing.m) {
                if !centered, let until, !isOpen {
                    Text(NoticeWording.appealBy(until))
                        .font(.footnote)
                        .foregroundStyle(Style.inkSecondary)
                        .transition(.opacity)
                        .accessibilityIdentifier("notice.appealBy")
                }
                if !centered { Spacer(minLength: 0) }
                Button {
                    if isOpen {
                        focused = false
                        center.cancelAppeal(notice.id)
                    } else {
                        center.startAppeal(notice.id)
                        focused = true
                    }
                } label: {
                    Text(isOpen ? NoticeWording.cancel : opener)
                        .contentTransition(.opacity)
                        .frame(minWidth: Metrics.tapTarget, minHeight: Metrics.tapTarget)
                        .contentShape(Rectangle())
                }
                .font(centered ? .subheadline : .subheadline.weight(.semibold))
                .buttonStyle(.borderless)
                .foregroundStyle(Style.accent)
                .disabled(state == .sending)
                .accessibilityIdentifier(isOpen ? "notice.cancel" : "notice.appeal")
            }
            if centered, let until, !isOpen {
                Text(NoticeWording.appealBy(until)).font(.footnote).foregroundStyle(Style.inkSecondary)
            }
            if isOpen {
                NoticeAppealField(notice: notice, center: center, focused: $focused)
                    .transition(reveal)
                    // Back from a placeholder on this screen (its decision changed while the person
                    // typed): the keyboard comes back to the words.
                    .onAppear {
                        if let screen, center.typingIn == .init(screen: screen, id: notice.id) { focused = true }
                    }
            }
        }
        .animation(reduceMotion ? nil : Motion.reveal, value: isOpen)
        .onChange(of: focused) { _, now in
            guard let screen else { return }
            let mine = NoticesCenter.TypingIn(screen: screen, id: notice.id)
            if now {
                center.typingIn = mine
            } else if center.typingIn == mine, let current = center.notice(notice.id), center.isDrawable(current) {
                // Let go by the person, not by the row turning into a placeholder under them.
                center.typingIn = nil
            }
        }
    }

    private var reveal: AnyTransition {
        reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .top))
    }
}

struct NoticeAppealField: View {
    let notice: ModerationNotice
    @Bindable var center: NoticesCenter
    var focused: FocusState<Bool>.Binding

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var state: NoticesCenter.AppealState? { center.appeals[notice.id] }
    private var sending: Bool { state == .sending }
    private var draft: Binding<String> {
        Binding { center.drafts[notice.id] ?? center.sentWords[notice.id] ?? "" } set: { center.drafts[notice.id] = $0 }
    }

    var body: some View {
        let counter = NoticeRules.appealCounter(center.drafts[notice.id] ?? "")
        let counterShows = counter != nil
        VStack(alignment: .leading, spacing: Spacing.xs) {
            HStack(alignment: .bottom, spacing: Spacing.s) {
                TextField(
                    text: draft, prompt: Text(NoticeWording.field).foregroundStyle(Style.inkSecondary), axis: .vertical
                ) { Text(NoticeWording.field) }
                    .lineLimit(1...6)
                    .multilineTextAlignment(.leading)
                    .font(.body)
                    .foregroundStyle(Style.ink)
                    .focused(focused)
                    .disabled(sending)
                    .onChange(of: center.drafts[notice.id]) { center.edited(notice.id) }
                    // Return on a hardware keyboard sends and Shift-Return makes a new line; composed text keeps its
                    // Return (docs/ui-reference.md, "Composers").
                    .onKeyPress(.return, phases: .down) { press in
                        guard !KeyboardComposition.isComposing, press.modifiers.isDisjoint(with: [.command, .control]) else { return .ignored }
                        if !press.modifiers.isDisjoint(with: [.shift, .option]) {
                            KeyboardComposition.insertNewLine()
                            return .handled
                        }
                        if center.canSend(notice.id) {
                            focused.wrappedValue = false
                            Task { await center.sendAppeal(notice.id) }
                        }
                        return .handled
                    }
                    .padding(.horizontal, Spacing.m)
                    .padding(.vertical, Spacing.s)
                    .frame(minHeight: Self.height)
                    .accessibilityIdentifier("notice.field")
                send
                    .padding(.trailing, Self.plateInset)
                    .padding(.bottom, Self.plateInset)
            }
            .background(Style.ink.opacity(0.07), in: RoundedRectangle(cornerRadius: Self.cornerRadius, style: .circular))
            HStack(alignment: .firstTextBaseline) {
                if let line {
                    Text(line)
                        .font(.footnote)
                        .foregroundStyle(Style.ink)
                        .transition(.opacity)
                        .accessibilityIdentifier("notice.failure")
                }
                Spacer(minLength: 0)
                if let left = counter {
                    Text("\(left)")
                        .font(.footnote)
                        .monospacedDigit()
                        .foregroundStyle(left < 0 ? Style.destructive : Style.inkSecondary)
                        .contentTransition(reduceMotion ? .identity : .numericText(value: Double(left)))
                        .accessibilityLabel(NoticeWording.counter(left))
                        .accessibilityIdentifier("notice.counter")
                }
            }
            .animation(reduceMotion ? nil : Motion.quick, value: line)
            .animation(reduceMotion ? nil : Motion.quick, value: counterShows)
            // The failure line is in the screen's own crossfade (its state); the counter is not.
            .crossfadesUnderReduceMotion(counterShows)
        }
        .onChange(of: line) { _, new in
            if let new {
                Haptic.failed.play()
                UIAccessibility.post(notification: .announcement, argument: new)
            }
        }
    }

    private var send: some View {
        let can = center.canSend(notice.id)
        return Button {
            focused.wrappedValue = false
            Task { await center.sendAppeal(notice.id) }
        } label: {
            ZStack {
                Circle().fill(Style.accent).frame(width: Self.plate, height: Self.plate)
                // The arrow in the card's color: white on the dark appearance's light accent has too little contrast.
                if sending {
                    ProgressView().controlSize(.small).tint(Style.card)
                } else {
                    Image(glyph: .send)
                        .font(.system(size: Self.plate * 0.45, weight: .semibold))
                        .foregroundStyle(Style.card)
                }
            }
            // 44 pt to touch around a 28 pt plate.
            .contentShape(Rectangle().inset(by: -(Metrics.tapTarget - Self.plate) / 2))
        }
        .buttonStyle(.plain)
        .opacity(can || sending ? 1 : 0.35)
        // While sending it takes no taps but is not drawn as disabled: the plate keeps its full color.
        .disabled(!can && !sending)
        .allowsHitTesting(can)
        .animation(Motion.quick, value: sending)
        .accessibilityLabel(sending ? NoticeWording.sending : NoticeWording.send)
        .accessibilityIdentifier("notice.send")
    }

    private var line: String? {
        guard case .failed(let failure)? = state else { return nil }
        switch failure {
        case .offline: return NoticeWording.offline
        case .couldNotSend: return NoticeWording.couldNotSend
        case .limited(let until): return NoticeWording.limited(until: until)
        }
    }

    /// The send plate's diameter.
    static let plate: CGFloat = 28
    /// Equal inset between Send and the appeal field's top, bottom and trailing edges.
    static let plateInset: CGFloat = Spacing.xs
    /// Concentric with the plate.
    static let cornerRadius: CGFloat = plate / 2 + plateInset
    /// One line's height, so the insets around the plate match.
    static let height: CGFloat = plate + 2 * plateInset
}

/// What the list's end asks for: the next page of this read of the list. A new read, or a page
/// that moved the cursor without a new row, asks again.
private struct PageAsk: Equatable {
    var list: Int
    var cursor: String?
}

extension EnvironmentValues {
    /// The Notices screen a view is on; nil elsewhere (the banned Passport).
    @Entry var noticesScreen: UUID?
}

#endif
