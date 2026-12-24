#if os(iOS)
import AuthenticationServices
import DesignSystem
import Messages
import PerfSignposts
import SwiftUI
import UIKit

// The intro's Messages step (docs/research/messages-placement.md §7): onboarding's, and the
// first update intro's one slide (docs/research/messages-update-intro.md §2). The step signs in
// and up in place, on the same page, with Passport's one sign-in form (`PassportSignInForm`):
// Continue with Apple, Continue with Email opening into the field, the code, the profile and the
// print (docs/research/messages-signin-flow.md, "One page that reveals itself").

/// How the sign-in on the step ended.
public nonisolated enum PassportSignInOutcome: Sendable, Equatable {
    /// Signed in, or signed up through the profile and the print: the step is done (onboarding
    /// goes on; an update intro ends with Done's resolve).
    case finished
    /// Not Now: the step is left.
    case notNow
    /// The account is banned. An update intro ends.
    case banned
}

/// The Messages engine for the step's sign-in: the app's, started on first use. Set by the app on
/// the intro (`IntroViewController.messagesEngine`).
public typealias IntroMessagesEngine = @MainActor () -> MessagesService

/// What the step says when no engine was wired (a build without Messages).
let messagesUnreachableLine = String(localized: "Messages can't be reached right now.")

/// The phone's step: the headline, its line and the conversation, then the sign-in at the foot,
/// on one page that scrolls. When a field opens and the keyboard rises, the conversation steps
/// aside and the page keeps the open field above the keyboard.
struct MessagesPage: View {
    @Bindable var model: IntroModel
    @State private var formHeight: CGFloat = 0
    @State private var headingHeight: CGFloat = 0
    @State private var pictureHeight: CGFloat = 0
    /// The scroll view's height over the keyboard (`visibleRoom`).
    @State private var room: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { proxy in
            ScrollViewReader { scroll in
                ScrollView {
                    VStack(spacing: 0) {
                        Color.clear.frame(height: 24)
                        MessagesHeading(model: model, compact: true)
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { headingHeight = $0 }
                            .background(alignment: .top) {
                                // The conversation's height, measured whether or not it shows.
                                MessagesConversation()
                                    .fixedSize(horizontal: false, vertical: true)
                                    .hidden()
                                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { pictureHeight = $0 }
                            }
                            // Measured while hidden too, so the choice holds.
                            .opacity(showsHeading ? 1 : 0)
                            .frame(height: showsHeading ? nil : 0, alignment: .top)
                        if model.messagesFlow?.stage == .notifications {
                            // The Turn On card: what a friend's message will look like.
                            NotificationPreviewBanner()
                                .padding(.top, 32)
                        } else if showsPicture(in: proxy.size.height) {
                            MessagesConversation()
                                .padding(.top, 24)
                                .entrance(3)
                                .transition(.opacity)
                        }
                        Spacer(minLength: 12)
                        MessagesForm(model: model, scroll: scroll, room: room)
                            .padding(.top, 14)
                            .padding(.bottom, 12)
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { formHeight = $0 }
                            .entrance(4)
                    }
                    // The room over the keyboard, where the scroll view says it.
                    .frame(minHeight: room > 0 ? min(room, proxy.size.height) : proxy.size.height)
                    // Room beside the page for the end of the headline's underline, which reaches past
                    // the words: the scroll view cut it on the iPhone SE.
                    .padding(.horizontal, 12)
                    .animation(reduceMotion ? IntroMotion.crossfade : Motion.reveal, value: model.messagesEngaged)
                    .animation(reduceMotion ? IntroMotion.crossfade : Motion.reveal, value: model.messagesFlow?.stage == .notifications)
                }
                .scrollBounceBehavior(.basedOnSize)
                .scrollDismissesKeyboard(.interactively)
                .visibleRoom($room)
                .padding(.horizontal, -12)
            }
        }
    }

    /// The headline steps aside while a field is open and it would not fit over the keyboard with
    /// the form: cut in half under the dawn window it read as broken (keyboard pass, 2026-12-05).
    private var showsHeading: Bool {
        guard model.messagesEngaged, room > 0, headingHeight > 0 else { return true }
        // The form's height has its own padding in it.
        return 24 + headingHeight + 12 + formHeight <= room
    }

    /// The conversation shows at the start, when the headline, it and the form all fit.
    private func showsPicture(in height: CGFloat) -> Bool {
        guard !model.messagesEngaged, model.messagesFlow?.stage != .print else { return false }
        return height >= 24 + headingHeight + 24 + pictureHeight + 12 + formHeight
    }
}

/// The step's sign-in: Passport's form with the intro's Not Now, or with no engine, the line
/// that says so over Not Now.
struct MessagesForm: View {
    @Bindable var model: IntroModel
    var scroll: ScrollViewProxy?
    /// The page's visible height over the keyboard (`PassportSignInForm.room`).
    var room: CGFloat = 0

    var body: some View {
        if let flow = model.messagesFlow {
            let generation = model.slideGeneration
            PassportSignInForm(
                flow: flow,
                place: .intro(
                    notNow: { model.messagesNotNow() },
                    finished: { model.passportEnded(.finished, generation: generation) }
                ),
                scroll: scroll,
                room: room,
                notNowHidden: { model.formHidesNotNow = $0 }
            )
            .onChange(of: flow.stage, initial: true) { _, stage in
                // A banned account ends the step (and an update intro) at once.
                if case .stopped = stage, flow.isBanned { model.passportEnded(.banned, generation: generation) }
            }
        } else {
            VStack(spacing: Spacing.m) {
                if let line = model.messagesLine {
                    Text(line)
                        .font(.subheadline.weight(.semibold))
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("introMessagesLine")
                }
                Button { model.messagesNotNow() } label: {
                    Text("Not Now")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(IntroStyle.text.opacity(0.7))
                        .frame(maxWidth: .infinity, minHeight: MessagesButtons.height)
                        .contentShape(.rect)
                }
                .accessibilityIdentifier("introNotNow")
            }
        }
    }
}

/// "Your Plain *account*" and what it is for; "*Your Profile*" once the account is in, as the sheet says it.
/// On the phone's page the line steps aside while a field is open, so the heading stays in view
/// over the fields and the keyboard (design round, 2026-12-05: it scrolled under the dawn).
struct MessagesHeading: View {
    var model: IntroModel
    /// The phone's page, where the keyboard leaves little room.
    var compact = false

    private var isProfile: Bool { model.messagesFlow?.stage == .handle || model.messagesFlow?.stage == .name }
    private var isNotifications: Bool { model.messagesFlow?.stage == .notifications }

    private var headline: DisplayText {
        if isProfile { return DisplayText(emphasis: String(localized: "Your Profile")) }
        if isNotifications { return DisplayText(emphasis: PassportNotificationsWords.title) }
        return DisplayText("Your Plain *account*")
    }

    var body: some View {
        VStack(spacing: 0) {
            headline
                .contentTransition(.opacity)
                .entrance(1)
            if !isProfile, !(compact && model.messagesEngaged) {
                // The same words as the sign-in sheet's heading (the Turn On card's own line).
                ViewThatFits(in: .horizontal) {
                    Text(isNotifications ? PassportNotificationsWords.benefit : PassportWords.accountLine)
                    Text(isNotifications ? PassportNotificationsWords.benefit : PassportWords.accountLineInTwo)
                }
                    .font(.title3)
                    // On the phone's page, the default page's cap: past it the line pushed the
                    // second way to sign in off a small screen.
                    .dynamicTypeSize(...(compact ? DynamicTypeSize.accessibility1 : .accessibility5))
                    .opacity(0.75)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 12)
                    .transition(.opacity)
                    .entrance(2)
            }
        }
    }
}

/// A still picture of a short conversation: Plain Team's hello, as it comes after a sign-up, and a
/// question back. True for someone with no friends on Plain yet; decorative, so VoiceOver skips it.
struct MessagesConversation: View {
    @ScaledMetric(relativeTo: .body) private var width: CGFloat = 280

    var body: some View {
        VStack(spacing: 6) {
            bubble(String(localized: "Hey, this is Plain Team. Ask anything about Plain."), mine: false)
            bubble(String(localized: "How do I reopen a tab?"), mine: true)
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
            // A bubble stops short of the other side, as in a chat.
            .padding(mine ? .leading : .trailing, 28)
            .frame(maxWidth: .infinity, alignment: mine ? .trailing : .leading)
    }
}

/// The sign-in's buttons' height: the intro's large button's, shared by Apple's button, Continue
/// with Email and Not Now on every place the sign-in shows.
enum MessagesButtons {
    static let height: CGFloat = 52
}
#endif

#if os(iOS)
/// Apple's "Continue with Apple" button (`ASAuthorizationAppleIDButton`), as a plain control: the
/// tap goes to the step, and Passport makes the request. Its style follows light and dark; a
/// spinner covers it while the trip is out.
struct AppleContinueButton: UIViewRepresentable {
    let busy: Bool
    var identifier = "introMessagesApple"
    let action: () -> Void
    @Environment(\.colorScheme) private var colorScheme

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
        button.isEnabled = !busy
        button.alpha = busy ? 0.35 : 1
        spinner.color = colorScheme == .dark ? .white : .black
        if busy { spinner.startAnimating() } else { spinner.stopAnimating() }
        button.accessibilityValue = busy ? String(localized: "In progress") : nil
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
