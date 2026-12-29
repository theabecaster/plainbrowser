#if os(iOS)
import BrowserCore
import DesignSystem
import SwiftUI

/// The composer, pinned to the sheet's foot and riding the keyboard, on the sheet's own paper
/// under a hairline (the header's mirror; no glass: it is part of the sheet, not floating).
///
/// What its place holds follows the account and the thread: the field; signed out, one button,
/// "Sign In to Comment", in the field's shape; on a phone still setting up, one button to finish;
/// one quiet line when commenting is paused or the account was ended.
struct SiteCommentsComposer: View {
    @Bindable var model: SiteCommentsModel
    /// The sheet's height: the field grows to a quarter of it at most.
    let sheetHeight: CGFloat
    @Environment(\.dynamicTypeSize) private var typeSize
    /// The composer's inner width: the page capsule's address is measured against it.
    @State private var width: CGFloat = 0

    /// Signed in, in a thread that takes writes: the field and what goes with it.
    private var writes: Bool {
        if case .signedIn = model.account { !model.isReadOnly } else { false }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // The friends `@` offers, above everything the composer holds (comment mentions,
            // design §1.6): the chat's strip, opening as it does there.
            if writes { strip }
            content
        }
        .padding(.horizontal, Spacing.l)
        .padding(.vertical, Spacing.s)
        .frame(maxWidth: CGFloat(FixedChoices.commentReadingWidth))
        .frame(maxWidth: .infinity)
        // The paper takes no touches, and the thread scrolls on behind it: without this ground a
        // tap that no control here takes (a grey Post, a gap) reached the comment behind it.
        .background { SiteCommentsComposerGround().ignoresSafeArea(edges: [.bottom, .horizontal]) }
        .background { PaperBackground().ignoresSafeArea(edges: [.bottom, .horizontal]) }
        .overlay(alignment: .top) { Rectangle().fill(Style.hairline).frame(height: 0.5) }
        .onChange(of: sheetHeight, initial: true) { model.field.room = sheetHeight }
        // A new address or text size is measured in the update that brings it; a new width in
        // the layout pass that makes it (`measurePage(width:)`).
        .onChange(of: model.page, initial: true) { measurePage(width: width) }
        .onChange(of: typeSize) { measurePage(width: width) }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            switch model.account {
            case .signedOut:
                signIn
            case .banned(let rule):
                line(SiteCommentsWording.banned(rule: rule))
            case .settingUp:
                finishSetup
            case .signedIn:
                if model.isReadOnly {
                    line(SiteCommentsWording.paused)
                } else {
                    if let target = model.replyTarget { replying(to: target.handle).transition(.opacity) }
                    // A reply shows both capsules, the reply's first (design §2.1).
                    if model.showsPage, let page = model.page { pageCapsule(page).transition(.opacity) }
                    field
                    if let failure = model.postFailure { failureLine(failure).transition(.opacity) }
                }
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { new in
            width = new
            measurePage(width: new)
        }
    }

    /// Tells the model the layout the page is measured against, then measures the address at
    /// it, in one step: a measure taken at an earlier width or text size never counts for this
    /// one (design §2.1).
    private func measurePage(width: CGFloat) {
        guard width > 0 else { return }
        let layout = SiteCommentsModel.PageLayout(width: width, textSize: model.textSizeNow())
        model.pageLayoutChanged(layout)
        guard let page = model.page else { return }
        model.pageMeasured(fits: Self.pageFits(page, width: width - Self.pageChrome, textSize: layout.textSize), page: page, layout: layout)
    }

    // MARK: Mentions

    /// The strip: the chat's rows in the chat's card, its height and opacity on `Motion.content`
    /// (a crossfade under Reduce Motion), always in place so it opens where it closed.
    private var strip: some View {
        let shown = model.stripHeight > 0
        return SiteCommentsMentionStrip(field: model.field, height: model.stripHeight)
            .frame(height: model.stripHeight)
            .opacity(shown ? 1 : 0)
            .padding(.bottom, shown ? Spacing.s : 0)
            .accessibilityHidden(!shown)
    }

    /// The page that will be sent (D3): the exact address, its scheme left out, up to 3 lines,
    /// with `xmark` to leave it out. A new address crossfades in.
    private func pageCapsule(_ page: String) -> some View {
        HStack(alignment: .top, spacing: Spacing.xs) {
            Text(SiteCommentsWording.shownPage(page))
                .font(.footnote)
                .foregroundStyle(Style.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, Spacing.xs)
                .contentTransition(.opacity)
                .accessibilityLabel(SiteCommentsWording.spokenPage(page))
                .accessibilityIdentifier("siteComments.page")
            Button { model.removePage() } label: {
                Label(SiteCommentsWording.leaveOutPage, systemImage: "xmark")
                    .labelStyle(.iconOnly)
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(Style.inkSecondary)
                    .frame(width: Self.capsuleButton, height: Self.capsuleButton)
                    .contentShape(Rectangle().inset(by: -10))
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("siteComments.removePage")
        }
        .padding(.leading, Spacing.m)
        .padding(.trailing, Spacing.xs)
        .background(Style.ink.opacity(0.07), in: RoundedRectangle(cornerRadius: Self.capsuleButton / 2 + Spacing.xs, style: .continuous))
    }

    /// The capsule's `xmark`, as the reply capsule's.
    static let capsuleButton: CGFloat = 24
    /// What the capsule takes around its address: its insets, the gap and the `xmark`.
    static var pageChrome: CGFloat { Spacing.m + Spacing.xs + Spacing.xs + capsuleButton }

    /// Whether `page` fits in 3 lines of footnote at `width` (design §2.1): one that does not is
    /// never sent, so nothing leaves unseen.
    static func pageFits(_ page: String, width: CGFloat, textSize: UIContentSizeCategory? = nil) -> Bool {
        guard width > 0 else { return false }
        let font = textSize.map { UIFont.preferredFont(forTextStyle: .footnote, compatibleWith: UITraitCollection(preferredContentSizeCategory: $0)) }
            ?? UIFont.preferredFont(forTextStyle: .footnote)
        let words = SiteCommentsWording.shownPage(page) as NSString
        let height = words.boundingRect(
            with: CGSize(width: width, height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: font], context: nil
        ).height
        return ceil(height) <= ceil(font.lineHeight * CGFloat(FixedChoices.commentMentionPageLines)) + 1
    }

    // MARK: The field

    private var field: some View {
        HStack(alignment: .bottom, spacing: Spacing.s) {
            // A text view (`SiteCommentsField`): friends' names are tokens in its text. Return on
            // the on-screen keyboard makes a new line, as in the chat's composer; Return on a
            // hardware keyboard posts (or picks from the strip), Shift-Return makes the new line;
            // composed text keeps its Return.
            SiteCommentsFieldView(
                field: model.field, maxHeight: CGFloat(lines) * UIFont.preferredFont(forTextStyle: .body).lineHeight,
                focusRequests: model.focusRequests, isEditable: !model.isPosting, takeFocus: { model.takeFocusRequest() }
            )
                // Also set on the text view itself; said here too, so no identifier around it can
                // stand in for it.
                .accessibilityIdentifier("siteComments.field")
                // The prompt in the secondary ink, not the fainter system placeholder: an empty
                // field that looks dimmed reads as one that can't be used.
                .overlay(alignment: .topLeading) {
                    if model.draft.isEmpty {
                        Text(model.isPosting ? SiteCommentsWording.posting : SiteCommentsWording.field)
                            .font(.body)
                            .foregroundStyle(Style.inkSecondary)
                            .lineLimit(1)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
                .padding(.horizontal, Spacing.m)
                .padding(.vertical, Spacing.s)
                .frame(minHeight: Self.fieldHeight)
                // A step darker than the paper, as the sheets' search field: it reads as a field.
                .background(Style.ink.opacity(0.07), in: RoundedRectangle(cornerRadius: Self.fieldHeight / 2, style: .continuous))
            if model.showsCounter {
                Text("\(model.charactersLeft)")
                    .font(.footnote)
                    .monospacedDigit()
                    .foregroundStyle(model.charactersLeft <= 0 ? Style.destructive : Style.inkSecondary)
                    .frame(minHeight: Self.fieldHeight)
                    .contentTransition(.numericText(value: Double(model.charactersLeft)))
                    .accessibilityLabel(SiteCommentsWording.counter(model.charactersLeft))
                    .transition(.opacity)
            }
            // Post shows only with text, and dims past the limit.
            if model.hasText {
                Button { model.post() } label: {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: Self.postSize))
                        .foregroundStyle(Style.accent)
                        .frame(width: Self.fieldHeight, height: Self.fieldHeight)
                        .contentShape(Rectangle().inset(by: -(Metrics.tapTarget - Self.fieldHeight) / 2))
                }
                .buttonStyle(.plain)
                .disabled(!model.canPost)
                .opacity(model.canPost ? 1 : 0.35)
                .accessibilityLabel(String(localized: "Post"))
                .accessibilityIdentifier("siteComments.post")
                .transition(Motion.prefersCrossfade ? .opacity : .opacity.combined(with: .scale(scale: 0.6)))
            }
        }
        .animation(SiteCommentsMotion.quick, value: model.hasText)
        .animation(SiteCommentsMotion.quick, value: model.showsCounter)
    }

    /// One line's field: the search field's 36 pt, so one line reads as a capsule and more lines
    /// keep its corners.
    static let fieldHeight: CGFloat = 36
    /// Post fills the field's height beside it.
    static let postSize: CGFloat = 30

    /// Up to five lines, or a quarter of the sheet, whichever is less.
    private var lines: Int {
        let line = UIFont.preferredFont(forTextStyle: .body).lineHeight
        let fit = Int((sheetHeight * CGFloat(FixedChoices.commentComposerShare) - 2 * Spacing.s) / line)
        return max(1, min(FixedChoices.commentComposerLines, fit))
    }

    // MARK: Replying, and what went wrong

    /// "Replying to @ana" with its way out, above the field.
    private func replying(to handle: String) -> some View {
        HStack(spacing: Spacing.xs) {
            Text(SiteCommentsWording.replying(to: handle))
                .font(.footnote)
                .foregroundStyle(Style.inkSecondary)
                .lineLimit(1)
            Button { model.cancelReply() } label: {
                Label(String(localized: "Cancel Reply"), systemImage: "xmark")
                    .labelStyle(.iconOnly)
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(Style.inkSecondary)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle().inset(by: -10))
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("siteComments.cancelReply")
        }
        .padding(.leading, Spacing.m)
        .padding(.trailing, Spacing.xs)
        .background(Style.ink.opacity(0.07), in: Capsule())
    }

    /// Why the post did not go, in one line under the field; Try Again only where it can help.
    private func failureLine(_ failure: SiteCommentsPostFailure) -> some View {
        // Side by side; stacked at the accessibility sizes, where the sentence needs the width.
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: Spacing.xs))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: Spacing.s))
        return layout {
            failureText(failure)
                .font(.footnote)
                .foregroundStyle(Style.ink)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("siteComments.postFailure")
            if !typeSize.isAccessibilitySize { Spacer(minLength: 0) }
            if failure.canRetry {
                Button(SiteCommentsWording.tryAgain) { model.post() }
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Style.accent)
                    .buttonStyle(.plain)
                    // The line stays a footnote's height; the target reaches 44 pt around the words.
                    .contentShape(Rectangle().inset(by: -Spacing.m))
                    .accessibilityIdentifier("siteComments.retryPost")
            }
        }
        .padding(.horizontal, Spacing.m)
    }

    /// The failure's sentence. A limit's wait counts down, once a second, until Post is back.
    @ViewBuilder private func failureText(_ failure: SiteCommentsPostFailure) -> some View {
        if case .limited = failure, let end = model.limitEnds {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                Text(SiteCommentsWording.limitLine(until: end, now: context.date))
            }
        } else {
            Text(SiteCommentsWording.message(failure))
        }
    }

    // MARK: No field

    /// Signed out: the field's place and shape hold the one button.
    private var signIn: some View {
        Button { model.signIn() } label: {
            Text(SiteCommentsWording.signIn)
                .font(.body.weight(.semibold))
                .foregroundStyle(Style.accent)
                .frame(maxWidth: .infinity, minHeight: Metrics.tapTarget)
                .background(Style.ink.opacity(0.07), in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("siteComments.signIn")
    }

    /// Signed in on a phone that is not set up: the Passport has the one action that finishes
    /// it (Start Fresh), or shows that it is about to be ready.
    private var finishSetup: some View {
        Button { model.signIn() } label: {
            Text(SiteCommentsWording.settingUp)
                .font(.body.weight(.semibold))
                .foregroundStyle(Style.accent)
                .frame(maxWidth: .infinity, minHeight: Metrics.tapTarget)
                .background(Style.ink.opacity(0.07), in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("siteComments.finishSetup")
    }

    private func line(_ text: String) -> some View {
        Text(text)
            .font(.footnote)
            .foregroundStyle(Style.inkSecondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity, minHeight: Self.fieldHeight)
            .accessibilityIdentifier("siteComments.notice")
    }
}

/// The composer's own touches, under its controls: the thread's scroll view takes them itself, so
/// a drag still scrolls the thread and pulls the keyboard down, and no comment behind the composer
/// is touched. With no thread to scroll they end here.
private struct SiteCommentsComposerGround: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView { Ground() }
    func updateUIView(_ view: UIView, context: Context) {}

    private final class Ground: UIView {
        override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
            guard super.hitTest(point, with: event) != nil else { return nil }
            // No further up than the sheet: the page behind it scrolls too.
            let sheet = sequence(first: self as UIResponder, next: \.next).first { $0 is UIViewController } as? UIViewController
            return sheet?.viewIfLoaded.flatMap { thread(in: $0, at: point) } ?? self
        }

        /// The first scroll view under `point`; the field, a scroll view too, is not one.
        private func thread(in view: UIView, at point: CGPoint) -> UIScrollView? {
            for child in view.subviews where !child.isHidden && !(child is UITextView) {
                if let scroll = child as? UIScrollView, scroll.bounds.contains(convert(point, to: scroll)) { return scroll }
                if let found = thread(in: child, at: point) { return found }
            }
            return nil
        }
    }
}
#endif
