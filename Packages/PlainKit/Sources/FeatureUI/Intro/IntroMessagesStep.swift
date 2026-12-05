#if os(iOS)
import DesignSystem
import PerfSignposts
import SwiftUI
import UIKit

// The intro's Messages step (docs/research/messages-placement.md §7): onboarding's, and the
// first update intro's one slide (docs/research/messages-update-intro.md §2). The offer only:
// sign-in, the handle and the print are Passport's (lane msg-passport), reached through
// `PassportEntry`, which the app wires up.

/// The way into Passport the step's buttons take.
public nonisolated enum PassportEntryMethod: String, Sendable {
    case apple, passkey
}

/// How a trip into Passport from the step ended.
public nonisolated enum PassportEntryOutcome: Sendable, Equatable {
    /// Signed in or up, through the handle and the print where Passport shows them: the step is
    /// done (onboarding goes on; an update intro ends with Done's resolve).
    case finished
    /// Back to the offer (Apple's sheet cancelled, a failure), with the failure's line under the
    /// buttons (messages-auth.md §10: "Couldn't sign in.", "You're offline." ...), or none.
    case offer(line: String?)
    /// The person left from inside Passport (Not Now on the handle): the step is left.
    case notNow
    /// The account is banned: moderation's notice was shown and closed. An update intro ends.
    case banned
}

/// One trip into Passport, from the step.
@MainActor
public struct PassportEntryRequest {
    public let method: PassportEntryMethod
    /// The intro's controller: the anchor for Apple's sheet and Passport's own screens. It lives
    /// in the intro's window, which survives a fold.
    public let presenter: UIViewController
    /// The intro's music, for Passport's own cues (`.passportHandle`, `.passportPrint`,
    /// `accent(.stamp)`, `setSheetUp`). Nil when none plays.
    public let music: IntroMusicRun?
    /// False once the step was left (Not Now, Skip, a link): late callbacks draw nothing. Work
    /// in flight is kept (a session a late sign-in made is stored; the chip resumes it).
    public let isCurrent: () -> Bool
    /// Call once, when the trip ends. Ignored once `isCurrent` is false.
    public let complete: (PassportEntryOutcome) -> Void
}

/// Passport's entry point, set by the app on the intro (`IntroViewController.passportEntry`).
public typealias PassportEntry = @MainActor (PassportEntryRequest) -> Void

/// What the step says when no entry was wired (a build without Passport).
let messagesUnreachableLine = "Messages can't be reached right now."

/// The phone's step: the headline, the line and the conversation; the buttons are the step
/// view's, pinned at the foot. When it does not fit, the picture goes first, then it scrolls.
struct MessagesStep: View {
    var body: some View {
        ViewThatFits(in: .vertical) {
            column(picture: true)
            column(picture: false)
            ScrollView {
                column(picture: false).padding(.vertical, 8)
            }
            .scrollBounceBehavior(.basedOnSize)
            .scrollIndicators(.hidden)
        }
    }

    private func column(picture: Bool) -> some View {
        VStack(spacing: 0) {
            Spacer(minLength: 16)
            MessagesHeading()
            if picture {
                MessagesConversation()
                    .padding(.top, 24)
                    .entrance(3)
            }
            Spacer(minLength: 12)
            Spacer(minLength: 0)
        }
    }
}

/// "*Messages*" and who it reaches.
struct MessagesHeading: View {
    var body: some View {
        VStack(spacing: 0) {
            DisplayText(lead: "", emphasis: "Messages", trail: "")
                .entrance(1)
            Text("For friends who use Plain. End-to-end encrypted.")
                .font(.title3)
                .opacity(0.75)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 12)
                .entrance(2)
        }
    }
}

/// A still picture of a short conversation: one bubble each side, no names, no frame. It shows a
/// conversation without promising anything; decorative, so VoiceOver skips it.
struct MessagesConversation: View {
    @ScaledMetric(relativeTo: .body) private var width: CGFloat = 280

    var body: some View {
        VStack(spacing: 6) {
            bubble("Dinner tonight?", mine: false)
            bubble("8 works.", mine: true)
        }
        .frame(maxWidth: min(width, IntroStyle.contentWidth))
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .accessibilityHidden(true)
    }

    private func bubble(_ text: String, mine: Bool) -> some View {
        Text(text)
            .font(.body)
            .foregroundStyle(mine ? Color.white : IntroStyle.text)
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background {
                let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
                if mine {
                    shape.fill(IntroStyle.action)
                } else {
                    shape.fill(Color(uiColor: IntroPaper.sheet))
                        .overlay { shape.strokeBorder(IntroStyle.text.opacity(0.12), lineWidth: 1) }
                }
            }
            .frame(maxWidth: .infinity, alignment: mine ? .trailing : .leading)
    }
}

/// Continue with Apple, Use a Passkey and Not Now, all full width; the failure's line above them.
/// While a trip into Passport is out, its button shows it is busy and neither starts another;
/// Not Now always works.
struct MessagesButtons: View {
    @Bindable var model: IntroModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Apple's button: black on light, white on dark.
    private static let appleFill = Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? .white : .black })
    private static let appleText = Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? .black : .white })

    var body: some View {
        VStack(spacing: 8) {
            if let line = model.messagesLine {
                Text(line)
                    .font(.subheadline.weight(.semibold))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .transition(.opacity)
                    .accessibilityIdentifier("introMessagesLine")
            }
            Button { model.startPassport(.apple) } label: {
                label("Continue with Apple", symbol: "apple.logo", method: .apple, color: Self.appleText)
            }
            .buttonStyle(.glassProminent)
            .tint(Self.appleFill)
            .controlSize(.large)
            .accessibilityIdentifier("introMessagesApple")
            Button { model.startPassport(.passkey) } label: {
                label("Use a Passkey", symbol: "person.badge.key.fill", method: .passkey, color: .white)
            }
            .introPrimaryButton()
            .accessibilityIdentifier("introMessagesPasskey")
            Button("Not Now") { model.messagesNotNow() }
                .font(.body.weight(.semibold))
                .foregroundStyle(IntroStyle.text.opacity(0.7))
                .frame(maxWidth: .infinity, minHeight: 44)
                .accessibilityIdentifier("introNotNow")
        }
        .animation(reduceMotion ? IntroMotion.crossfade : Motion.quick, value: model.messagesLine)
        .animation(reduceMotion ? IntroMotion.crossfade : Motion.quick, value: model.messagesPending)
    }

    private func label(_ title: String, symbol: String, method: PassportEntryMethod, color: Color) -> some View {
        ZStack {
            Label(title, systemImage: symbol)
                .font(.headline)
                .opacity(model.messagesPending == method ? 0 : 1)
            if model.messagesPending == method {
                ProgressView().tint(color)
            }
        }
        .foregroundStyle(color)
        .frame(maxWidth: .infinity, minHeight: 36)
        .accessibilityValue(model.messagesPending == method ? "In progress" : "")
    }
}
#endif
