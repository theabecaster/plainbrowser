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
    /// This window is in front: on an iPad, another window can keep Plain active while this one is
    /// in the background (review 125-1). Read from this window's scene: presented hosting
    /// controllers do not get a dependable `scenePhase`.
    @State private var front = false
    @State private var asked = false
    /// The last acknowledgment of the ban's entry failed; `retries` asks again.
    @State private var ackFailed = false
    @State private var retries = 0
    /// The Notices link shows: set from the list with an explicit animation, so Sign Out and
    /// Delete Account below move with it (a strip showed them step 27 pt in one frame under a
    /// value-scoped `.animation`, 2026-12-10).
    @State private var listed = false
    /// The section is in the scroll view's visible part: the ban's entry is acknowledged, told
    /// and counted on screen only then, and asked again when it scrolls back in (reviews 110-1,
    /// 112-1). False until the scroll view says so: the action is called on appearing when the
    /// section is already in view.
    @State private var inView = false
    /// The ban's entry this section counts on screen (`rowAppeared`), while it is in view.
    @State private var counted: String?

    var body: some View {
        VStack(spacing: Spacing.m) {
            // Drawn, or its acknowledgment owed: the same either way (a failed acknowledgment never
            // changes what shows; it is asked again on the next connection or activation).
            if let shown = notices.banShown {
                let ban = shown.notice
                // What the ban stops; what it was for is in the reason line above.
                Text(NoticeWording.banStops)
                    .font(.subheadline)
                    .foregroundStyle(Style.ink)
                    .transition(.opacity)
                    // Drawn and in view, at each revision it shows: no toast says it again (another
                    // entry's toast waits). Out of view it is told when it scrolls back in.
                    .task(id: visible ? ban.key : nil) { if visible { notices.told([ban.key]) } }
                standing(ban, shown.standing)
                    .transition(.opacity)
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
        .animation(reduceMotion ? nil : Motion.content, value: notices.banShown?.notice)
        .crossfadesUnderReduceMotion(
            "\(String(describing: notices.banShown?.notice.key))|\(String(describing: notices.banShown.map { notices.appeals[$0.notice.id] }))|\(listed)"
        )
        .onScrollVisibilityChange(threshold: 0.5) { inView = $0 }
        .readsSceneFront($front)
        // The ban's entry counts as on screen only while the section is in view (an appeal's
        // answer acknowledges through it); another ban in the same place moves the count.
        .onChange(of: visible ? notices.banShown?.notice.id : nil) { _, id in count(id) }
        .onDisappear {
            inView = false
            count(nil)
        }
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
        .task(id: BanAsk(ban: standingBan?.key, retry: retries, inView: visible)) {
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
        // And when the phone's connection comes back, again after each try that failed (each try
        // moves `retries`, so the wait starts over; review 122-2).
        .task(id: ackFailed ? retries : nil) {
            guard ackFailed, await NetworkPath.shared.returns() else { return }
            retries &+= 1
        }
    }

    private struct BanAsk: Equatable {
        var ban: ModerationNotice.Key?
        var retry: Int
        var inView: Bool
    }

    /// Moves the on-screen count to `id` (nil: none). Called twice with the same value, it does
    /// nothing, so a disappearance and the change it causes never count twice.
    private func count(_ id: String?) {
        guard id != counted else { return }
        if let counted { notices.rowDisappeared(counted) }
        if let id { notices.rowAppeared(id) }
        counted = id
    }

    /// In view in a window in front: only then is the ban's entry seen.
    private var visible: Bool { inView && front }

    /// The standing ban's entry as held, drawn or not.
    private var standingBan: ModerationNotice? { notices.standingBan }

    /// True when the ban's entry is drawn, or there is none. Only while the section is in view,
    /// checked as each acknowledgment leaves.
    private func acknowledgeBan() async -> Bool {
        await notices.acknowledgeBan(stillShown: { _ in visible })
    }

    /// Asked and not answered yet: the server may still turn the link into the appeal.
    private var waiting: Bool { !asked }

    @ViewBuilder private func standing(_ ban: ModerationNotice, _ standing: NoticeRules.Standing) -> some View {
        switch standing {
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
                    Text(verbatim: "“\(note)”").foregroundStyle(Style.inkSecondary).accessibilityIdentifier("notice.note")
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
