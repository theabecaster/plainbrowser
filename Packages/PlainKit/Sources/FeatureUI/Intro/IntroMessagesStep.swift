#if os(iOS)
import AuthenticationServices
import DesignSystem
import Messages
import PerfSignposts
import SwiftUI
import UIKit

// The intro's Messages step: onboarding's, and the first update intro's one slide. It signs in
// and up in place, with Passport's one sign-in form (`PassportSignInForm`).

/// How the sign-in on the step ended.
public nonisolated enum PassportSignInOutcome: Sendable, Equatable {
    /// Signed in, or signed up through the profile and the print.
    case finished
    case notNow
    /// The account is banned. An update intro ends.
    case banned
}

/// The Messages engine for the step's sign-in: the app's, started on first use.
public typealias IntroMessagesEngine = @MainActor () -> MessagesService

/// Shown when no engine was wired (a build without Messages).
let messagesUnreachableLine = String(localized: "Messages can't be reached right now.")

/// The phone's step, on one page that scrolls. When a field opens and the keyboard rises, the
/// conversation steps aside and the page keeps the open field above the keyboard.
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
                                MessagesConversation()
                                    .fixedSize(horizontal: false, vertical: true)
                                    .hidden()
                                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { pictureHeight = $0 }
                            }
                            .opacity(showsHeading ? 1 : 0)
                            .frame(height: showsHeading ? nil : 0, alignment: .top)
                        if model.messagesFlow?.stage == .notifications {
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
                    .frame(minHeight: room > 0 ? min(room, proxy.size.height) : proxy.size.height)
                    // Room for the end of the headline's underline, which reaches past the words: the scroll view cut
                    // it.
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

    /// The headline steps aside while a field is open and it would not fit over the keyboard with the
    /// form.
    private var showsHeading: Bool {
        guard model.messagesEngaged, room > 0, headingHeight > 0 else { return true }
        // The form's height has its own padding in it.
        return 24 + headingHeight + 12 + formHeight <= room
    }

    private func showsPicture(in height: CGFloat) -> Bool {
        guard !model.messagesEngaged, model.messagesFlow?.stage != .print else { return false }
        return height >= 24 + headingHeight + 24 + pictureHeight + 12 + formHeight
    }
}

/// Passport's form with the intro's Not Now, or with no engine, the line that says so over Not
/// Now.
struct MessagesForm: View {
    @Bindable var model: IntroModel
    var scroll: ScrollViewProxy?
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

/// The step's heading and line; "*Your Profile*" once the account is in, as the sheet says it. On
/// the phone's page the line steps aside while a field is open, so the heading stays in view.
struct MessagesHeading: View {
    var model: IntroModel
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
                ViewThatFits(in: .horizontal) {
                    Text(isNotifications ? PassportNotificationsWords.benefit : PassportWords.accountLine)
                    Text(isNotifications ? PassportNotificationsWords.benefit : PassportWords.accountLineInTwo)
                }
                    .font(.title3)
                    // Past this the line pushed the second way to sign in off a small screen.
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

/// A still picture of a short conversation, true for someone with no friends on Plain yet.
/// Decorative: VoiceOver skips it.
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
            .padding(mine ? .leading : .trailing, 28)
            .frame(maxWidth: .infinity, alignment: mine ? .trailing : .leading)
    }
}

/// The height shared by Apple's button, Continue with Email and Not Now wherever the sign-in
/// shows.
enum MessagesButtons {
    static let height: CGFloat = 52
}
#endif

#if os(iOS)
/// Apple's "Continue with Apple" button (`ASAuthorizationAppleIDButton`), as a plain control: the
/// tap goes to the step, and Passport makes the request. A spinner covers it while the trip is
/// out.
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
