#if os(iOS)
import BrowserCore
import DesignSystem
import SwiftUI

/// One comment or reply: who and when, the text, then its action line. Flat on the sheet's paper:
/// a thread is for reading, so a comment has no card, avatar or badge of its own. The username is
/// a button: it opens the person (`SiteCommentAuthorTap`).
///
/// ```
/// @ana  4h
/// The text, in body, with links in the accent.
/// 2 Replies                         Reply   ♡ 12   ···
/// ```
///
/// The action line is one 44 pt row: the sub-thread's button at its leading end (a root with
/// replies), Reply, the heart and the menu at its trailing end, quiet until they say something
/// (the heart takes the accent once liked). At the accessibility sizes the sub-thread's button
/// gets its own line.
struct SiteCommentRow: View {
    let comment: SiteComment
    let model: SiteCommentsModel
    /// A root's thread, for its sub-thread button; nil for a reply.
    var thread: SiteCommentThread?
    /// The account manages the site. Handed down by the list, not read here: the claims can come
    /// after the rows, and a row of the lazy list did not always see them come.
    let isManaged: Bool
    @Environment(\.dynamicTypeSize) private var typeSize
    /// Bumped by a like: the heart's one pop.
    @State private var likes = 0
    /// The comment the sheet opened at: its ground holds the accent, in and out on its own
    /// motion (`SiteCommentsMotion.tintIn`, `tintOut`), so a row the scroll brings in fades in too.
    @State private var tinted = false
    /// VoiceOver lands on the comment the sheet opened at: its first element, the username.
    @AccessibilityFocusState private var isFocusTarget: Bool

    private var isReply: Bool { thread == nil }
    private var isHighlighted: Bool { model.highlighted == comment.id }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            words
            if typeSize.isAccessibilitySize {
                actions(withReplies: false)
                if showsRepliesButton { repliesButton }
            } else {
                actions(withReplies: true)
            }
        }
        .padding(.leading, isReply ? CGFloat(FixedChoices.commentReplyIndent) : 0)
        .padding(.horizontal, Spacing.l)
        .frame(maxWidth: CGFloat(FixedChoices.commentReadingWidth), alignment: .leading)
        .frame(maxWidth: .infinity)
        .opacity(comment.isPending ? FixedChoices.commentPendingOpacity : 1)
        // Opened from a card in Messages: the comment's ground holds the accent, then lets go.
        .background(Style.accent.opacity(tinted ? FixedChoices.commentSharedTintOpacity : 0))
        .contentShape(Rectangle())
        // One piece when the list moves it: the heart and the menu keep their place in the row.
        .geometryGroup()
        .contextMenu { if hasMenu { menuItems } }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(model.openedAt == comment.id ? "siteComment.openedAt" : "siteComment")
        // As it shows: on screen already, or brought there by the scroll.
        .task(id: isHighlighted) { arrived() }
    }

    /// The comment the sheet opened at, as it shows (design lead, 2026-12-10): VoiceOver moves to
    /// it, so it is the first thing read, and its tint comes in fast; when the hold ends it fades.
    private func arrived() {
        if isHighlighted { isFocusTarget = true }
        guard tinted != isHighlighted else { return }
        withAnimation(isHighlighted ? SiteCommentsMotion.tintIn : SiteCommentsMotion.tintOut) { tinted = isHighlighted }
    }

    // MARK: Who, when and the text

    /// Two VoiceOver elements: the username ("@ana, commenter", a button where it opens the
    /// person), then "4 hours ago, <text>, 12 likes, 2 replies" with the menu's items as its
    /// actions.
    private var words: some View {
        VStack(alignment: .leading, spacing: Spacing.xxs) {
            if comment.state == .deleted {
                Text(SiteCommentsWording.deleted)
                    .font(.body)
                    .foregroundStyle(Style.inkSecondary)
                    .padding(.top, Spacing.m)
                    .accessibilityLabel(SiteCommentsWording.deleted)
                    .accessibilityFocused($isFocusTarget)
            } else {
                let parsed = SiteCommentText.parse(comment.body, mentions: comment.mentions)
                let drawableMentions = parsed.mentions
                meta
                Text(SiteCommentText.attributed(
                    comment.body, parsed: parsed, prefix: comment.replyTo, accent: Style.accent, quiet: Style.inkSecondary,
                    tappable: true
                ))
                    .font(.body)
                    .foregroundStyle(Style.ink)
                    .tint(Style.accent)
                    .fixedSize(horizontal: false, vertical: true)
                    .environment(\.openURL, OpenURLAction { url in
                        // A mention opens its person; any other address is a link.
                        if let account = SiteCommentText.mentionAccount(url) {
                            if let mention = drawableMentions.first(where: { $0.accountID == account }) { model.openMention(mention, in: comment) }
                        } else {
                            model.openLink(url, in: comment)
                        }
                        return .handled
                    })
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(spokenLabel(parsed: parsed))
                    .accessibilityActions { textActions(links: parsed.links) }
                    .overlay { mentionElements(mentions: parsed.mentions) }
                    .contentTransition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
    }

    /// Each mention, its own VoiceOver element after the text (design §5): its name, a button
    /// where a tap opens the person. The elements share one frame, the text's, so the frame
    /// gives them no order: each takes a sort priority by its place in the text, inside a
    /// container of their own.
    private func mentionElements(mentions list: [SiteCommentMention]) -> some View {
        ZStack {
            ForEach(Array(list.enumerated()), id: \.offset) { index, mention in
                let name = mention.shown(in: comment.body)
                let opens = model.mentionTap(mention, in: comment) != .none
                Color.clear
                    .accessibilityElement()
                    .accessibilityLabel(name)
                    .accessibilityAddTraits(opens ? .isButton : [])
                    .accessibilityHint(opens ? SiteCommentsWording.openHint : "")
                    .accessibilityAction { if opens { model.openMention(mention, in: comment) } }
                    .accessibilityIdentifier("siteComment.mention")
                    .accessibilitySortPriority(Double(list.count - index))
            }
        }
        .accessibilityElement(children: .contain)
    }

    /// Each link, by where it goes ("Open nytimes.com"; two to one site by more than that), then
    /// the menu's items.
    @ViewBuilder private func textActions(links: [CommentLinks.Link]) -> some View {
        ForEach(Array(zip(links, SiteCommentText.spokenNames(links)).enumerated()), id: \.offset) { _, item in
            Button(String(localized: "Open \(item.1)")) { model.openLink(item.0.url, in: comment) }
        }
        if hasMenu { menuItems }
    }

    /// The username and the age on one line; stacked from the first accessibility size. The
    /// line is a 44 pt target where the username opens the person: the row's top margin is part
    /// of it, so the text keeps its place under the username.
    @ViewBuilder private var meta: some View {
        let age = Text(comment.isPending ? SiteCommentsWording.posting : SiteCommentsWording.age(of: comment.created, now: model.currentDate))
            .font(.footnote).foregroundStyle(Style.inkSecondary).monospacedDigit()
            .accessibilityHidden(true)
        Group {
            if typeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 0) {
                    if comment.isPinned { pin }
                    author.accessibilityFocused($isFocusTarget)
                    age
                }
            } else {
                HStack(alignment: .lastTextBaseline, spacing: Spacing.s) {
                    if comment.isPinned { pin }
                    author.accessibilityFocused($isFocusTarget)
                    age.layoutPriority(1)
                }
            }
        }
        .padding(.top, typeSize.isAccessibilitySize ? Spacing.m : 0)
    }

    /// The owner's pin, before the username.
    private var pin: some View {
        Image(systemName: "pin.fill")
            .font(.footnote)
            .imageScale(.small)
            .foregroundStyle(Style.accent)
            .transition(.opacity)
            .accessibilityLabel(SiteCommentsWording.pinned)
    }

    /// "@ana": a button where a tap opens the person (their card, one's own Passport, or the
    /// sign-in first), else the words alone.
    @ViewBuilder private var author: some View {
        let tap = model.authorTap(comment)
        let label = Text("@\(comment.handle ?? "")").font(.footnote.weight(.semibold)).foregroundStyle(Style.ink).lineLimit(1)
        if tap == .none {
            label
                .frame(minHeight: Metrics.tapTarget, alignment: .bottomLeading)
                .accessibilityLabel(SiteCommentsWording.commenter(comment.handle ?? ""))
        } else {
            Button { model.openAuthor(comment) } label: { label }
                .buttonStyle(SiteCommentAuthorStyle())
                .accessibilityLabel(SiteCommentsWording.commenter(comment.handle ?? ""))
                .accessibilityHint(SiteCommentsWording.openHint)
                .accessibilityIdentifier("siteComment.author")
        }
    }

    private func spokenLabel(parsed: SiteCommentText.Parsed) -> String {
        var parts: [String] = []
        parts.append(comment.isPending ? String(localized: "Sending") : SiteCommentsWording.spokenAge(of: comment.created, now: model.currentDate))
        parts.append(SiteCommentText.spoken(comment.body, parsed: parsed, prefix: comment.replyTo))
        if comment.likeCount > 0 { parts.append(SiteCommentsWording.likes(comment.likeCount)) }
        if comment.replyCount > 0 { parts.append(SiteCommentsWording.spokenReplies(comment.replyCount)) }
        return parts.joined(separator: ", ")
    }

    // MARK: The action line

    private var showsRepliesButton: Bool { (thread?.root.replyCount ?? 0) > 0 }

    private func actions(withReplies: Bool) -> some View {
        HStack(spacing: 0) {
            if withReplies, showsRepliesButton { repliesButton }
            Spacer(minLength: 0)
            if model.canReply(comment) {
                Button(String(localized: "Reply")) { model.reply(to: comment) }
                    .buttonStyle(SiteCommentActionStyle())
                    .accessibilityIdentifier("siteComment.reply")
            }
            if model.showsHeart(comment) { heart }
            if hasMenu {
                Menu { menuItems } label: {
                    Label(String(localized: "More"), systemImage: "ellipsis").labelStyle(.iconOnly)
                }
                .menuStyle(.button)
                .buttonStyle(SiteCommentActionStyle(alignment: .trailing))
                .accessibilityIdentifier("siteComment.more")
            }
        }
        .frame(minHeight: showsAnyAction || (withReplies && showsRepliesButton) ? Metrics.tapTarget : Spacing.m)
    }

    private var showsAnyAction: Bool {
        model.canReply(comment) || model.showsHeart(comment) || hasMenu
    }

    /// "2 Replies", and "Hide Replies" in the same place once open: the text swaps, nothing else
    /// moves (no chevron).
    private var repliesButton: some View {
        let isExpanded = thread?.isExpanded ?? false
        let count = thread?.root.replyCount ?? 0
        return Button(isExpanded ? SiteCommentsWording.hideReplies : SiteCommentsWording.replies(count)) {
            if let thread { model.toggleReplies(of: thread.id) }
        }
        .buttonStyle(SiteCommentActionStyle(color: Style.accent, alignment: .leading))
        .contentTransition(.opacity)
        .accessibilityLabel(SiteCommentsWording.replies(count))
        .accessibilityValue(isExpanded ? String(localized: "expanded") : String(localized: "collapsed"))
        .accessibilityIdentifier("siteComment.replies")
    }

    /// The heart and its count (hidden at 0). Liked: filled, in the accent, with one small pop.
    private var heart: some View {
        Button { model.toggleLike(comment) } label: {
            HStack(spacing: Spacing.xs) {
                Image(systemName: comment.isLiked ? "heart.fill" : "heart")
                    .keyframeAnimator(initialValue: 1.0, trigger: likes) { view, scale in
                        view.scaleEffect(scale)
                    } keyframes: { _ in
                        LinearKeyframe(SiteCommentRow.likePop, duration: SiteCommentRow.likePopRise)
                        SpringKeyframe(1.0, spring: Spring(duration: 0.32, bounce: 0.12))
                    }
                if comment.likeCount > 0 {
                    Text("\(comment.likeCount)")
                        .monospacedDigit()
                        .contentTransition(.numericText(value: Double(comment.likeCount)))
                }
            }
        }
        .buttonStyle(SiteCommentActionStyle(color: comment.isLiked ? Style.accent : Style.inkSecondary))
        .onChange(of: comment.isLiked) { _, isLiked in
            if isLiked, !Motion.prefersCrossfade { likes += 1 }
        }
        .accessibilityLabel(String(localized: "Like"))
        .accessibilityValue(comment.likeCount > 0 ? comment.likeCount.formatted() : "")
        .accessibilityAddTraits(comment.isLiked ? .isSelected : [])
        .accessibilityIdentifier("siteComment.like")
    }

    /// The heart's pop: up to this size in `likePopRise`, then back on `Motion.cardReturn`'s
    /// spring (0.32 s, bounce 0.12): the finger's tap answered, no more.
    static let likePop = 1.22
    static let likePopRise = 0.08

    // MARK: The menu (the long press, the ellipsis button and VoiceOver's actions)

    private var hasMenu: Bool { (comment.state == .visible && !comment.isPending) || (isManaged && model.canUnhide(comment)) }

    @ViewBuilder private var menuItems: some View {
        if model.canReply(comment) {
            Button { model.reply(to: comment) } label: { Label(String(localized: "Reply"), systemImage: "arrowshape.turn.up.left") }
        }
        if model.showsHeart(comment) {
            Button { model.toggleLike(comment) } label: {
                if comment.isLiked {
                    Label(String(localized: "Unlike"), systemImage: "heart.slash")
                } else {
                    Label(String(localized: "Like"), systemImage: "heart")
                }
            }
        }
        if isManaged { ownerItems }
        if comment.state == .visible { commonItems }
    }

    /// The site's owner's: Hide or Unhide, Pin or Unpin. Nobody else has them.
    @ViewBuilder private var ownerItems: some View {
        if model.canHide(comment) {
            Button { model.setHidden(true, comment) } label: { Label(SiteCommentsWording.hide, systemImage: "eye.slash") }
        } else if model.canUnhide(comment) {
            Button { model.setHidden(false, comment) } label: { Label(SiteCommentsWording.unhide, systemImage: "eye") }
        }
        if model.canPin(comment) {
            Button { model.setPinned(!comment.isPinned, comment) } label: {
                Label(comment.isPinned ? SiteCommentsWording.unpin : SiteCommentsWording.pin, systemImage: comment.isPinned ? "pin.slash" : "pin")
            }
        }
    }

    @ViewBuilder private var commonItems: some View {
        Button { model.copy(comment) } label: { Label(String(localized: "Copy Text"), systemImage: "doc.on.doc") }
        if model.canSendInMessages(comment) {
            Button { model.onSendInMessages(comment) } label: { Label(String(localized: "Send in Messages"), systemImage: "paperplane") }
        }
        if model.canAddFriend(comment), let handle = comment.handle {
            if let conversation = model.conversation(withAuthorOf: comment) {
                Button { model.onMessageFriend?(conversation) } label: {
                    Label(String(localized: "Message @\(handle)"), systemImage: "bubble.left")
                }
            } else {
                // The same person card the username opens: one way to a person.
                Button {
                    if model.authorTap(comment) == .person { model.openAuthor(comment) } else { model.onAddFriend?(handle) }
                } label: { Label(AddFriendsWording.addHandle(handle), glyph: .addFriend) }
            }
        }
        // One's own name in someone's comment (design §1.4): removed for good, no confirmation.
        if model.canRemoveMyName(comment) {
            Button { model.removeMyName(from: comment) } label: {
                Label(SiteCommentsWording.removeMyName, systemImage: SiteCommentsWording.removeMyNameGlyph)
            }
        }
        Section {
            if model.canReport(comment) {
                Button { model.report(comment) } label: { Label(String(localized: "Report"), systemImage: "flag") }
            }
            if model.canBlock(comment), let handle = comment.handle {
                Button { model.block(comment) } label: { Label(String(localized: "Block @\(handle)"), glyph: .block) }
            }
            if model.canDelete(comment) {
                Button(role: .destructive) { model.delete(comment) } label: { Label(String(localized: "Delete"), systemImage: "trash") }
            }
        }
    }
}

/// The username's button: the words as they are, at the foot of a target 44 pt tall and at
/// least 44 wide that takes the row's top margin above them (a tap there was nobody's), so the
/// text keeps its place right under the username. A short name's target reaches past it, over the
/// age, and takes no room of its own: the gap to the age is the same after every name. Dimmed while pressed, as the row's other
/// controls are.
struct SiteCommentAuthorStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .frame(minHeight: Metrics.tapTarget, alignment: .bottomLeading)
            .contentShape(TapWidth(minimum: Metrics.tapTarget))
            .opacity(configuration.isPressed ? 0.35 : 1)
            .animation(Motion.quick, value: configuration.isPressed)
    }
}

/// A view's own frame, at least `minimum` wide from its leading edge (a shape is mirrored with the
/// layout right to left). Not on the main actor, as `Shape` asks.
private nonisolated struct TapWidth: Shape {
    let minimum: CGFloat

    func path(in rect: CGRect) -> Path {
        Path(CGRect(x: rect.minX, y: rect.minY, width: max(rect.width, minimum), height: rect.height))
    }
}

/// A comment's action (Reply, the heart, the menu, the sub-thread's button): footnote, semibold,
/// quiet unless told otherwise, a 44 pt target, dimmed while pressed as the sheet header's
/// controls are.
struct SiteCommentActionStyle: ButtonStyle {
    var color = Style.inkSecondary
    var alignment = Alignment.center
    /// A control at the row's edge (the menu, the sub-thread's button): its glyph or word lines up
    /// with the text's margin, and the target reaches past it.
    static let edgeWidth: CGFloat = 32

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.footnote.weight(.semibold))
            .foregroundStyle(color)
            .lineLimit(1)
            // The words and glyphs sit `Spacing.xl` apart; each target reaches 44 pt around its own.
            .padding(.horizontal, alignment == .center ? Spacing.m : 0)
            .frame(minWidth: alignment == .center ? Metrics.tapTarget : Self.edgeWidth, minHeight: Metrics.tapTarget, alignment: alignment)
            .contentShape(Rectangle().inset(by: alignment == .center ? 0 : -(Metrics.tapTarget - Self.edgeWidth) / 2))
            .opacity(configuration.isPressed ? 0.35 : 1)
            .animation(Motion.quick, value: configuration.isPressed)
    }
}
#endif
