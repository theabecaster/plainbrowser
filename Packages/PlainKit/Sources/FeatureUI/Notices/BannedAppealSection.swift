#if os(iOS)
import BrowserCore
import DesignSystem
import Messages
import SwiftUI

/// The banned Passport's part of Notices. Where no in-app appeal is open the support link shows.
///
/// The ban's entry is acknowledged before its appeal shows: the appeal window starts when the person
/// could first read it. Until the server answers, the link's place is held, so nothing jumps.
struct BannedAppealSection: View {
    @Bindable var notices: NoticesCenter
    let environment: PassportEnvironment
    let supportURL: URL
    var onOpenNotices: (() -> Void)?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// This window is in front: on an iPad, another window can keep Plain active while this one is
    /// behind. Read from this window's scene: presented hosting controllers do not get a dependable
    /// `scenePhase`.
    @State private var front = false
    @State private var asked = false
    @State private var ackFailed = false
    @State private var retries = 0
    /// The Notices link shows. Set from the list with an explicit animation, so Sign Out and Delete
    /// Account below move with it; under a value-scoped `.animation` they jump.
    @State private var listed = false
    /// The section is in the scroll view's visible part: only then is the ban's entry acknowledged, told
    /// and counted on screen. False until the scroll view says so; its action is called on appearing
    /// when the section is already in view.
    @State private var inView = false
    @State private var counted: String?

    var body: some View {
        VStack(spacing: Spacing.m) {
            // Drawn, or its acknowledgment owed: the same either way (a failed acknowledgment never
            // changes what shows; it is asked again on the next connection or activation).
            if let shown = notices.banShown {
                let ban = shown.notice
                Text(NoticeWording.banStops)
                    .font(.subheadline)
                    .foregroundStyle(Style.ink)
                    .transition(.opacity)
                    // Drawn and in view, at each revision it shows: no toast says it again.
                    .task(id: visible ? ban.key : nil) { if visible { notices.told([ban.key]) } }
                standing(ban, shown.standing)
                    .transition(.opacity)
            } else {
                link
                    // Held invisible while the server is asked, so the review line never swaps under the person's
                    // eyes.
                    .opacity(waiting ? 0 : 1)
                    .animation(Motion.crossfadeAnimation, value: waiting)
                    .accessibilityHidden(waiting)
                    // Nothing opens from a link nobody can see.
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
        // The ban's entry and each step of its appeal move what is below. Under Reduce Motion places
        // take their end at once and the Passport crossfades (docs/ui-motion.md): a crossfade curve
        // here would still slide Sign Out.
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
            // The first look sets it as it is; a later change moves on the curve, except under Reduce
            // Motion (see above).
            if old == empty || reduceMotion { listed = !empty; return }
            withAnimation(Motion.quick) { listed = !empty }
        }
        // Keyed by the standing ban's revision, so the revision on screen is the one acknowledged: the
        // first look reads the list if needed, then acknowledges; a newer revision starts it again,
        // cancelling what was under way. A read that brought the entry restarts it with the entry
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
        // A failed acknowledgment is asked again after the next read of the list, while the ban's
        // entry is still not drawn.
        .onChange(of: notices.pagesOf) { if ackFailed { retries &+= 1 } }
        // And when the phone's connection comes back. Each try moves `retries`, so the wait starts
        // over after one that failed.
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

    private func count(_ id: String?) {
        guard id != counted else { return }
        if let counted { notices.rowDisappeared(counted) }
        if let id { notices.rowAppeared(id) }
        counted = id
    }

    /// In view in a window in front: only then is the ban's entry seen.
    private var visible: Bool { inView && front }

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
            // No appeal open (the window closed, or a standing this build doesn't know): "Questions:",
            // never a review it can't give (docs/state-rules.md).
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
