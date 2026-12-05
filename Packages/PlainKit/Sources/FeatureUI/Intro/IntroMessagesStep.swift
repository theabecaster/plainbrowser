#if os(iOS)
import AuthenticationServices
import DesignSystem
import PerfSignposts
import SwiftUI
import UIKit

// The intro's Messages step (docs/research/messages-placement.md §7): onboarding's, and the
// first update intro's one slide (docs/research/messages-update-intro.md §2). The offer only:
// sign-in, the handle and the print are Passport's (lane msg-passport), reached through
// `PassportSignIn`, which the app wires up.

/// The way into Passport the step's buttons take.
public nonisolated enum PassportSignInMethod: String, Sendable {
    case apple, passkey
}

/// How a trip into Passport from the step ended.
public nonisolated enum PassportSignInOutcome: Sendable, Equatable {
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
public struct PassportSignInRequest {
    public let method: PassportSignInMethod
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
    public let complete: (PassportSignInOutcome) -> Void
}

/// Passport's entry point, set by the app on the intro (`IntroViewController.passportSignIn`).
public typealias PassportSignIn = @MainActor (PassportSignInRequest) -> Void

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

    /// A fixed gap under the window, the room left over below: the words and the picture stay
    /// put when a failure's line appears over the buttons.
    private func column(picture: Bool) -> some View {
        VStack(spacing: 0) {
            Color.clear.frame(height: 24)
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
            // One sentence a line: "End-to-end" never breaks at its hyphen.
            Text("For friends who use Plain.\nEnd-to-end encrypted.")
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

    /// Drawn with the conversation's own tokens (`MessagesDesign`), so the promise looks like
    /// the product: the user's bubble in ink, the friend's a paper card with its hairline.
    private func bubble(_ text: String, mine: Bool) -> some View {
        let insets = ChatMetrics.bubbleInsets
        return Text(text)
            .font(.body)
            .foregroundStyle(Color(uiColor: mine ? MessagesDesign.ownText : MessagesDesign.theirText))
            .padding(.horizontal, insets.left)
            .padding(.vertical, insets.top)
            .background {
                let shape = RoundedRectangle(cornerRadius: MessagesDesign.bubbleRadius, style: .continuous)
                if mine {
                    shape.fill(Color(uiColor: MessagesDesign.ownBubble))
                } else {
                    shape.fill(Color(uiColor: MessagesDesign.theirBubble))
                        .overlay { shape.strokeBorder(Color(uiColor: Palette.paperHairline), lineWidth: 0.5) }
                }
            }
            .frame(maxWidth: .infinity, alignment: mine ? .trailing : .leading)
    }
}

/// Continue with Apple, Use a Passkey and Not Now, all full width and the same height; the
/// failure's line above them.
/// While a trip into Passport is out, its button shows it is busy and neither starts another;
/// Not Now always works.
struct MessagesButtons: View {
    @Bindable var model: IntroModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The large glass button's height as drawn: Apple's button and Not Now take it too, so the
    /// three are the same height at every text size.
    @State private var buttonHeight: CGFloat = MessagesButtons.height

    /// The buttons' height before the glass button is measured.
    static let height: CGFloat = 52

    var body: some View {
        VStack(spacing: 8) {
            if let line = model.messagesLine {
                Text(line)
                    .font(.subheadline.weight(.semibold))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .transition(.opacity)
                    .padding(.bottom, 4)
                    .accessibilityIdentifier("introMessagesLine")
            }
            // Apple's own control (black on light, white on dark), as its guidelines ask.
            AppleContinueButton(busy: model.messagesPending == .apple) { model.startPassport(.apple) }
                .frame(maxWidth: .infinity, minHeight: buttonHeight, maxHeight: buttonHeight)
            Button { model.startPassport(.passkey) } label: {
                label("Use a Passkey", symbol: "person.badge.key.fill", method: .passkey, color: .white)
            }
            .introPrimaryButton()
            .onGeometryChange(for: CGFloat.self, of: { $0.size.height }, action: { buttonHeight = $0 })
            .accessibilityIdentifier("introMessagesPasskey")
            // The intro's quiet Not Now, as wide and tall as the buttons above it.
            Button { model.messagesNotNow() } label: {
                Text("Not Now")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(IntroStyle.text.opacity(0.7))
                    .frame(maxWidth: .infinity, minHeight: buttonHeight)
                    .contentShape(.rect)
            }
            .accessibilityIdentifier("introNotNow")
        }
        .animation(reduceMotion ? IntroMotion.crossfade : Motion.quick, value: model.messagesLine)
        .animation(reduceMotion ? IntroMotion.crossfade : Motion.quick, value: model.messagesPending)
    }

    private func label(_ title: String, symbol: String, method: PassportSignInMethod, color: Color) -> some View {
        ZStack {
            Label(title, systemImage: symbol)
                .font(.headline)
                // One line that shrinks to fit at the large sizes, not cut to "Use a Pass…": the
                // glass capsule keeps its height, so a second line would spill out of it.
                .lineLimit(1)
                .minimumScaleFactor(0.6)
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

#if os(iOS)
/// Apple's "Continue with Apple" button (`ASAuthorizationAppleIDButton`), as a plain control: the
/// tap goes to the step, and Passport makes the request. Its style follows light and dark; a
/// spinner covers it while the trip is out. The Passport's offer uses the same control, so the
/// two ways in look the same wherever they are offered.
struct AppleContinueButton: UIViewRepresentable {
    let busy: Bool
    /// The button's identifier (UI tests): the intro's by default.
    var identifier = "introMessagesApple"
    let action: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    /// A `.disabled` around it (the Passport's footer while another way in runs) reaches the
    /// UIKit button: it dims and VoiceOver says so.
    @Environment(\.isEnabled) private var isEnabled

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIView {
        let host = UIView()
        host.backgroundColor = .clear
        let spinner = UIActivityIndicatorView(style: .medium)
        spinner.translatesAutoresizingMaskIntoConstraints = false
        spinner.hidesWhenStopped = true
        host.addSubview(spinner)
        NSLayoutConstraint.activate([
            spinner.centerXAnchor.constraint(equalTo: host.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: host.centerYAnchor),
        ])
        context.coordinator.spinner = spinner
        install(in: host, context: context)
        return host
    }

    func updateUIView(_ host: UIView, context: Context) {
        context.coordinator.action = action
        if context.coordinator.scheme != colorScheme { install(in: host, context: context) }
        guard let button = context.coordinator.button, let spinner = context.coordinator.spinner else { return }
        button.isEnabled = isEnabled && !busy
        button.alpha = button.isEnabled ? 1 : 0.35
        spinner.color = colorScheme == .dark ? .white : .black
        if busy { spinner.startAnimating() } else { spinner.stopAnimating() }
        button.accessibilityValue = busy ? "In progress" : nil
    }

    /// The style is fixed when the button is made: a new one for a change of light and dark.
    private func install(in host: UIView, context: Context) {
        context.coordinator.button?.removeFromSuperview()
        let button = ASAuthorizationAppleIDButton(
            authorizationButtonType: .continue, authorizationButtonStyle: colorScheme == .dark ? .white : .black)
        // A capsule at any height, as the glass button beside it.
        button.cornerRadius = 100
        button.translatesAutoresizingMaskIntoConstraints = false
        button.addTarget(context.coordinator, action: #selector(Coordinator.tapped), for: .touchUpInside)
        button.accessibilityIdentifier = identifier
        host.insertSubview(button, at: 0)
        NSLayoutConstraint.activate([
            button.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            button.trailingAnchor.constraint(equalTo: host.trailingAnchor),
            button.topAnchor.constraint(equalTo: host.topAnchor),
            button.bottomAnchor.constraint(equalTo: host.bottomAnchor),
        ])
        context.coordinator.button = button
        context.coordinator.scheme = colorScheme
        context.coordinator.action = action
    }

    final class Coordinator: NSObject {
        var button: ASAuthorizationAppleIDButton?
        var spinner: UIActivityIndicatorView?
        var scheme: ColorScheme?
        var action: () -> Void = {}

        @objc func tapped() { action() }
    }
}
#endif
