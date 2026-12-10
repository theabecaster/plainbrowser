#if os(iOS)
import BrowserCore
import DesignSystem
import Messages
import SwiftUI

/// The banned Passport's part of Notices (design §4, "A banned account"): what the ban stops
/// (what it was for joins the reason line, `NoticeWording.banReason`), "Think it's a mistake? Ask for a Review" opening the appeal field in place,
/// then "Appeal sent", then the answer; under it, the account's other entries. Where no in-app
/// appeal is open (an old server, the window closed, answered) the support link shows, as before.
///
/// The ban's entry is acknowledged before its appeal shows: the window starts when the person
/// could first read it. Until the server answers, the link's place is held, so nothing jumps.
struct BannedAppealSection: View {
    @Bindable var notices: NoticesCenter
    let environment: PassportEnvironment
    let supportURL: URL
    var onOpenNotices: (() -> Void)?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var asked = false
    /// The Notices link shows: set from the list with an explicit animation, so Sign Out and
    /// Delete Account below move with it (a strip showed them step 27 pt in one frame under a
    /// value-scoped `.animation`, 2026-12-10).
    @State private var listed = false

    var body: some View {
        VStack(spacing: Spacing.m) {
            if let ban = notices.ban {
                // What the ban stops; what it was for is in the reason line above.
                Text(NoticeWording.banStops)
                    .font(.subheadline)
                    .foregroundStyle(Style.ink)
                    .modifier(FadesInOnArrival(when: reduceMotion))
                    .transition(.opacity)
                    // Drawn, at each revision it shows: no toast says it again (another entry's
                    // toast waits).
                    .task(id: ban.key) { notices.told([ban.key]) }
                standing(ban)
                    .transition(.opacity)
            } else {
                link
                    // Held invisible while the server is asked, so the review line never swaps
                    // under the person's eyes; shown as before when Notices can't help.
                    .opacity(waiting ? 0 : 1)
                    .accessibilityHidden(waiting)
            }
            if listed, let onOpenNotices {
                Button(action: onOpenNotices) {
                    Label { Text(NoticeWording.title) } icon: { Image(glyph: .notices) }
                        .font(.subheadline)
                        .padding(.vertical, Spacing.s)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .foregroundStyle(Style.accent)
                .frame(minHeight: Metrics.tapTarget)
                .accessibilityIdentifier("banned.notices")
                .modifier(FadesInOnArrival(when: reduceMotion))
                .transition(.opacity)
            }
        }
        // The ban's entry and each step of its appeal move what is below on the curve. Under
        // Reduce Motion places take their end at once and what arrives fades in where it stands
        // (`FadesInOnArrival`, docs/ui-motion.md §4.4): a crossfade curve here still slid Sign Out
        // (a strip, 2026-12-10).
        .animation(reduceMotion ? nil : Motion.content, value: notices.ban)
        .onChange(of: notices.others.isEmpty, initial: true) { old, empty in
            guard listed == empty else { return }
            // The first look sets it as it is; a change after it moves on the curve. Under
            // Reduce Motion places take their end at once and the link alone fades in
            // (`FadesInOnArrival`, docs/ui-motion.md §4.4).
            if old == empty || reduceMotion { listed = !empty; return }
            withAnimation(Motion.quick) { listed = !empty }
        }
        .task {
            // The ban's entry is what this screen is for: read now unless it is already here.
            await notices.refresh(force: notices.ban == nil)
            await acknowledgeBan()
            asked = true
        }
        // A newer revision of the ban (its appeal answered) while this is on screen: acknowledged
        // in turn, so its answer shows here.
        .onChange(of: standingBan?.key) { _, _ in Task { await acknowledgeBan() } }
    }

    /// The standing ban's entry as held, drawn or not.
    private var standingBan: ModerationNotice? {
        notices.notices.first { $0.kind == .ban && $0.state == .active }
    }

    private func acknowledgeBan() async {
        guard let ban = standingBan, !notices.isDrawable(ban) else { return }
        await notices.acknowledge([ban])
    }

    /// Asked and not answered yet: the server may still turn the link into the appeal.
    private var waiting: Bool { !asked }

    @ViewBuilder private func standing(_ ban: ModerationNotice) -> some View {
        switch NoticeRules.standing(ban) {
        case .canAppeal(let until):
            NoticeAppealArea(notice: ban, center: notices, until: until, opener: NoticeWording.askForReview, centered: true)
                .frame(maxWidth: 420)
                .modifier(FadesInOnArrival(when: reduceMotion))
        case .waiting(let since):
            WaitingLine(since: since, justSent: notices.justSent.contains(ban.id)) { notices.settledSent(ban.id) }
                .modifier(FadesInOnArrival(when: reduceMotion))
        case .answered(let appeal):
            VStack(spacing: Spacing.xs) {
                Text(NoticeWording.kept).foregroundStyle(Style.ink).accessibilityIdentifier("notice.answered")
                if let line = NoticeWording.answer(appeal.answer) { Text(line).foregroundStyle(Style.ink) }
                if let note = appeal.note, !note.isEmpty {
                    Text("“\(note)”").foregroundStyle(Style.inkSecondary).accessibilityIdentifier("notice.note")
                }
                SupportLink(url: supportURL)
            }
            .font(.subheadline)
            .modifier(FadesInOnArrival(when: reduceMotion))
        default:
            link
                .modifier(FadesInOnArrival(when: reduceMotion))
        }
    }

    private var link: some View {
        Link(destination: supportURL) {
            Text(NoticeWording.askForReview)
                .font(.subheadline)
                .foregroundStyle(Style.accent)
                .padding(.vertical, Spacing.s)
                .contentShape(Rectangle())
        }
        .tint(Style.accent)
        .accessibilityIdentifier("banned.support")
    }
}

/// Under Reduce Motion, a view that arrives fades in where it stands while what is around it
/// takes its place at once (docs/ui-motion.md §4.4); otherwise nothing.
private struct FadesInOnArrival: ViewModifier {
    let when: Bool
    @State private var shown = false

    func body(content: Content) -> some View {
        content
            .opacity(!when || shown ? 1 : 0)
            .onAppear {
                guard when else { return }
                withAnimation(Motion.crossfadeAnimation) { shown = true }
            }
    }
}
#endif
