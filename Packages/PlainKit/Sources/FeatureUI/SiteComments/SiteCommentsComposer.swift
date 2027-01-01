#if os(iOS)
import BrowserCore
import DesignSystem
import SwiftUI

/// The composer, pinned to the sheet's foot and riding the keyboard. Its place holds the field; signed
/// out or still setting up, one button; one quiet line when commenting is paused or the account was
/// ended.
struct SiteCommentsComposer: View {
    @Bindable var model: SiteCommentsModel
    /// The sheet's height: the field grows to a quarter of it at most.
    let sheetHeight: CGFloat
    @Environment(\.dynamicTypeSize) private var typeSize
    /// The composer's inner width: the page capsule's address is measured against it.
    @State private var width: CGFloat = 0

    private var writes: Bool {
        if case .signedIn = model.account { !model.isReadOnly } else { false }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if writes { strip }
            content
        }
        .padding(.horizontal, Spacing.l)
        .padding(.vertical, Spacing.s)
        .frame(maxWidth: CGFloat(FixedChoices.commentReadingWidth))
        .frame(maxWidth: .infinity)
        // The paper takes no touches: without this ground a tap that no control here takes would reach the
        // comment behind it.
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

    /// Tells the model the layout, then measures the address at it in one step, so a measure at an earlier
    /// width or text size never counts for this one.
    private func measurePage(width: CGFloat) {
        guard width > 0 else { return }
        let layout = SiteCommentsModel.PageLayout(width: width, textSize: model.textSizeNow())
        model.pageLayoutChanged(layout)
        guard let page = model.page else { return }
        model.pageMeasured(fits: Self.pageFits(page, width: width - Self.pageChrome, textSize: layout.textSize), page: page, layout: layout)
    }

    // MARK: Mentions

    private var strip: some View {
        let shown = model.stripHeight > 0
        return SiteCommentsMentionStrip(field: model.field, height: model.stripHeight)
            .frame(height: model.stripHeight)
            .opacity(shown ? 1 : 0)
            .padding(.bottom, shown ? Spacing.s : 0)
            .accessibilityHidden(!shown)
    }

    /// The page that will be sent: the exact address, its scheme left out, up to 3 lines.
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

    static let capsuleButton: CGFloat = 24
    static var pageChrome: CGFloat { Spacing.m + Spacing.xs + Spacing.xs + capsuleButton }

    /// Whether `page` fits in 3 lines of footnote at `width`. One that does not is never sent, so nothing
    /// leaves unseen.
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
            // Return on a hardware keyboard posts (or picks from the strip) and Shift-Return makes a new line;
            // composed text keeps its Return.
            SiteCommentsFieldView(
                field: model.field, maxHeight: CGFloat(lines) * UIFont.preferredFont(forTextStyle: .body).lineHeight,
                focusRequests: model.focusRequests, isEditable: !model.isPosting, takeFocus: { model.takeFocusRequest() }
            )
                // Also set on the text view itself; said here too, so no identifier around it can
                // stand in for it.
                .accessibilityIdentifier("siteComments.field")
                // The secondary ink: the fainter system placeholder reads as a disabled field.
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
                // A step darker than the paper, so it reads as a field.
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

    static let fieldHeight: CGFloat = 36
    static let postSize: CGFloat = 30

    /// Up to five lines, or a quarter of the sheet, whichever is less.
    private var lines: Int {
        let line = UIFont.preferredFont(forTextStyle: .body).lineHeight
        let fit = Int((sheetHeight * CGFloat(FixedChoices.commentComposerShare) - 2 * Spacing.s) / line)
        return max(1, min(FixedChoices.commentComposerLines, fit))
    }

    // MARK: Replying, and what went wrong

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

    /// Signed in on a phone that is not set up: opens the Passport, which has the one action that finishes
    /// it.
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

/// The composer's own touches, under its controls: they go to the thread's scroll view, so a drag still
/// scrolls the thread and pulls the keyboard down. With no thread to scroll they end here.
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
