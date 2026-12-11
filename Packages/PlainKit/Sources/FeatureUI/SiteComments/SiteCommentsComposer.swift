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
    var isFocused: FocusState<Bool>.Binding
    /// The sheet's height: the field grows to a quarter of it at most.
    let sheetHeight: CGFloat
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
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
                    field
                    if let failure = model.postFailure { failureLine(failure).transition(.opacity) }
                }
            }
        }
        .padding(.horizontal, Spacing.l)
        .padding(.vertical, Spacing.s)
        .frame(maxWidth: CGFloat(FixedChoices.commentReadingWidth))
        .frame(maxWidth: .infinity)
        .background { PaperBackground().ignoresSafeArea(edges: [.bottom, .horizontal]) }
        .overlay(alignment: .top) { Rectangle().fill(Style.hairline).frame(height: 0.5) }
    }

    // MARK: The field

    private var field: some View {
        HStack(alignment: .bottom, spacing: Spacing.s) {
            // The prompt in the secondary ink, not the fainter system placeholder: an empty field
            // that looks dimmed reads as one that can't be used.
            TextField(
                text: $model.draft,
                prompt: Text(model.isPosting ? SiteCommentsWording.posting : SiteCommentsWording.field).foregroundStyle(Style.inkSecondary),
                axis: .vertical
            ) { Text(SiteCommentsWording.field) }
                .lineLimit(1...lines)
                .font(.body)
                .foregroundStyle(Style.ink)
                .focused(isFocused)
                .disabled(model.isPosting)
                .onChange(of: model.draft) { model.draftChanged() }
                // Return on the on-screen keyboard makes a new line, as in the chat's composer;
                // Return on a hardware keyboard posts, and Shift-Return makes the new line. Key
                // presses reach here from hardware keyboards only; composed text keeps its Return.
                .onKeyPress(.return, phases: .down) { press in
                    // Command and Control belong to the system and the app's shortcuts.
                    guard !KeyboardComposition.isComposing, press.modifiers.isDisjoint(with: [.command, .control]) else { return .ignored }
                    if !press.modifiers.isDisjoint(with: [.shift, .option]) {
                        KeyboardComposition.insertNewLine()
                        return .handled
                    }
                    if model.canPost { model.post() }
                    return .handled
                }
                .padding(.horizontal, Spacing.m)
                .padding(.vertical, Spacing.s)
                .frame(minHeight: Self.fieldHeight)
                // A step darker than the paper, as the sheets' search field: it reads as a field.
                .background(Style.ink.opacity(0.07), in: RoundedRectangle(cornerRadius: Self.fieldHeight / 2, style: .continuous))
                .accessibilityIdentifier("siteComments.field")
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
#endif
