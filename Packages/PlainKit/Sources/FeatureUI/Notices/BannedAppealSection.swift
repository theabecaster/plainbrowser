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
    /// The last acknowledgment of the ban's entry failed; `retries` asks again.
    @State private var ackFailed = false
    @State private var retries = 0
    /// The Notices link shows: set from the list with an explicit animation, so Sign Out and
    /// Delete Account below move with it (a strip showed them step 27 pt in one frame under a
    /// value-scoped `.animation`, 2026-12-10).
    @State private var listed = false
    /// The section is in the scroll view's visible part: the ban's entry is acknowledged only
    /// then, and asked again when it scrolls back in (review 110-1, L3).
    @State private var inView = true

    var body: some View {
        VStack(spacing: Spacing.m) {
            if let ban = notices.ban {
                // What the ban stops; what it was for is in the reason line above.
                Text(NoticeWording.banStops)
                    .font(.subheadline)
                    .foregroundStyle(Style.ink)
                    .transition(.opacity)
                    // Drawn, at each revision it shows: no toast says it again (another entry's
                    // toast waits).
                    .task(id: ban.key) { notices.told([ban.key]) }
                standing(ban)
                    .transition(.opacity)
                    .onAppear { notices.rowAppeared(ban.id) }
                    .onDisappear { notices.rowDisappeared(ban.id) }
                    // Another ban in the same place keeps the view: the count follows the entry.
                    .onChange(of: ban.id) { old, new in
                        notices.rowDisappeared(old)
                        notices.rowAppeared(new)
                    }
            } else {
                link
                    // Held invisible while the server is asked, so the review line never swaps
                    // under the person's eyes; shown as before when Notices can't help.
                    .opacity(waiting ? 0 : 1)
                    // Only its opacity changes (its place is held), so it fades in either way.
                    .animation(Motion.crossfadeAnimation, value: waiting)
                    .accessibilityHidden(waiting)
                    // Invisible, it takes no tap: nothing opens from a link nobody can see.
                    .allowsHitTesting(!waiting)
                    .disabled(waiting)
            }
            if listed, let onOpenNotices {
                Button(action: onOpenNotices) {
                    // The whole 44-point target is the button's, not only its label.
                    Label { Text(NoticeWording.title) } icon: { Image(glyph: .notices) }
                        .font(.subheadline)
                        .padding(.vertical, Spacing.s)
                        .frame(minHeight: Metrics.tapTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .foregroundStyle(Style.accent)
                .accessibilityIdentifier("banned.notices")
                .transition(.opacity)
            }
        }
        // The ban's entry and each step of its appeal move what is below on the curve. Under
        // Reduce Motion places take their end at once and the Passport crossfades from how it was
        // (docs/ui-motion.md §4.4): a crossfade curve here still slid Sign Out (a strip,
        // 2026-12-10).
        .animation(reduceMotion ? nil : Motion.content, value: notices.ban)
        .crossfadesUnderReduceMotion(
            "\(String(describing: notices.ban?.key))|\(String(describing: notices.ban.map { notices.appeals[$0.id] }))|\(listed)"
        )
        .onScrollVisibilityChange(threshold: 0.5) { inView = $0 }
        .onChange(of: notices.others.isEmpty, initial: true) { old, empty in
            guard listed == empty else { return }
            // The first look sets it as it is; a change after it moves on the curve. Under
            // Reduce Motion places take their end at once and the Passport crossfades
            // (`crossfadesUnderReduceMotion` above, docs/ui-motion.md §4.4).
            if old == empty || reduceMotion { listed = !empty; return }
            withAnimation(Motion.quick) { listed = !empty }
        }
        // One task of this view, keyed by the standing ban's revision: the first look reads the
        // list (at once when the ban's entry is not held, drawn or not; otherwise only when the
        // last read is old), then acknowledges it; a newer revision (its appeal answered, or
        // another ban) starts it again, cancelling what was under way, so the revision on screen
        // is the one acknowledged. A read that brought the entry restarts it with the entry
        // held, so it is not forced twice. Leaving the screen cancels it: nothing off screen is
        // acknowledged.
        .task(id: BanAsk(ban: standingBan?.key, retry: retries, inView: inView)) {
            if !asked {
                await notices.refresh(force: standingBan == nil)
                guard !Task.isCancelled else { return }
            }
            let done = await acknowledgeBan()
            guard !Task.isCancelled else { return }
            asked = true
            ackFailed = !done
        }
        // An acknowledgment that failed (offline) is asked again after the next read of the list
        // (an activation, a push), while the ban's entry is still not drawn.
        .onChange(of: notices.pagesOf) { if ackFailed { retries &+= 1 } }
    }

    private struct BanAsk: Equatable {
        var ban: ModerationNotice.Key?
        var retry: Int
        var inView: Bool
    }

    /// The standing ban's entry as held, drawn or not.
    private var standingBan: ModerationNotice? {
        notices.notices.first { $0.kind == .ban && $0.state == .active }
    }

    /// True when the ban's entry is drawn, or there is none.
    private func acknowledgeBan() async -> Bool {
        guard let ban = standingBan, !notices.isDrawable(ban) else { return true }
        // Only while the section is in view, checked as each acknowledgment leaves.
        return await notices.acknowledge([ban], stillShown: { _ in inView })
    }

    /// Asked and not answered yet: the server may still turn the link into the appeal.
    private var waiting: Bool { !asked }

    @ViewBuilder private func standing(_ ban: ModerationNotice) -> some View {
        switch NoticeRules.standing(ban) {
        case .canAppeal(let until):
            NoticeAppealArea(notice: ban, center: notices, until: until, opener: NoticeWording.askForReview, centered: true)
                .frame(maxWidth: 420)
        case .waiting(let since):
            WaitingLine(since: since, justSent: notices.justSent.contains(ban.id)) { notices.settledSent(ban.id) }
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
        default:
            // No appeal open (the window closed, or a standing this build doesn't know):
            // "Questions:", never a review it can't give (docs/state-rules.md). "Ask for a Review"
            // stays for an open window and for a server without Notices.
            SupportLink(url: supportURL)
        }
    }

    private var link: some View {
        Link(destination: supportURL) {
            Text(NoticeWording.askForReview)
                .font(.subheadline)
                .foregroundStyle(Style.accent)
                .padding(.vertical, Spacing.s)
                .frame(minHeight: Metrics.tapTarget)
                .contentShape(Rectangle())
        }
        .tint(Style.accent)
        .accessibilityIdentifier("banned.support")
    }
}

#endif
