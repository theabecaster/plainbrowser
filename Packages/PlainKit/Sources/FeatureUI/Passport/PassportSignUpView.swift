#if os(iOS)
import BrowserCore
import DesignSystem
import Messages
import PerfSignposts
import SwiftUI

// MARK: - Buttons

/// A full-width button's label: the title, with its glyph, or a spinner in the glyph's place
/// while its own action runs.
struct PassportButtonLabel: View {
    var title: String
    var systemImage: String?
    var isBusy = false

    var body: some View {
        HStack(spacing: Spacing.s) {
            if isBusy {
                ProgressView().controlSize(.small).tint(.primary)
            } else if let systemImage {
                Image(systemName: systemImage).accessibilityHidden(true)
            }
            Text(title)
        }
        .font(.headline)
        .frame(maxWidth: .infinity, minHeight: 30)
    }
}

extension View {
    /// The one main button of a Passport screen: the accent, a step deeper so its white label
    /// holds 4.5:1 (the intro's main button color), at the large control size.
    func passportMainButton() -> some View {
        modifier(PassportMainButton())
    }

    /// A second button of the same size beside it.
    /// A second button of the same size beside it; a destructive one (a request's Delete) in the
    /// red every Delete in Plain wears.
    func passportSecondButton(role: ButtonRole? = nil) -> some View {
        let color = role == .destructive ? Style.destructive : Style.ink
        return buttonStyle(.bordered)
            .tint(color)
            .foregroundStyle(color)
            .controlSize(.large)
            .buttonBorderShape(.capsule)
    }

    /// A screen's column on wide sheets: the intro's content width.
    func passportColumn() -> some View {
        frame(maxWidth: IntroStyle.contentWidth).frame(maxWidth: .infinity)
    }
}

/// One line of state under a control: why something did not happen. It keeps its height while
/// empty, so nothing under it moves when it arrives.
struct PassportLine: View {
    var text: String?
    var isProblem = false

    var body: some View {
        Text(text ?? " ")
            .font(.footnote)
            .foregroundStyle(isProblem ? problemInk : Style.inkSecondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .opacity(text == nil ? 0 : 1)
            .animation(Motion.quick, value: text)
            .accessibilityHidden(text == nil)
    }
}

/// Under the sign-in buttons: continuing agrees to the terms, both documents one tap away
/// (App Store guideline 1.2: users agree to terms that do not tolerate objectionable content
/// before they can post; docs/app-store-readiness.md). Shown wherever an account can be made,
/// the Passport's sheet and the intro alike.
struct PassportTermsLine: View {
    var environment: PassportEnvironment

    var body: some View {
        Text(Self.text(environment))
            .font(.footnote)
            .foregroundStyle(Style.inkSecondary)
            .tint(Style.accent)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity)
    }

    /// "By continuing, you agree to the Terms of Use and Privacy Policy.", the two names links.
    static func text(_ environment: PassportEnvironment) -> AttributedString {
        var line = AttributedString(localized: "By continuing, you agree to the Terms of Use and Privacy Policy.")
        for (name, url) in [("Terms of Use", environment.termsURL), ("Privacy Policy", environment.privacyPolicyURL)] {
            if let range = line.range(of: name) { line[range].link = url }
        }
        return line
    }
}

/// The main button's look. Disabled, its label takes the supporting ink: white on the muted
/// fill cannot be read.
private struct PassportMainButton: ViewModifier {
    @Environment(\.isEnabled) private var isEnabled

    func body(content: Content) -> some View {
        content
            .buttonStyle(.borderedProminent)
            .tint(IntroStyle.action)
            .foregroundStyle(isEnabled ? Color.white : Style.inkSecondary)
            .controlSize(.large)
            .buttonBorderShape(.capsule)
    }
}

/// A problem's words on paper: system red is 3.6:1 on the paper in light, so the light value is
/// a step deeper (6:1). The ring and the symbol keep the system red.
private let problemInk = Color(uiColor: UIColor { traits in
    traits.userInterfaceStyle == .dark ? .systemRed : UIColor(red: 0.72, green: 0.11, blue: 0.10, alpha: 1)
})

// MARK: - Sign up

/// Signing in and signing up on one sheet of paper that reveals itself in place
/// (docs/research/messages-signin-flow.md, "One page that reveals itself"): the card, the
/// heading, then the one sign-in form the intro shows too (`PassportSignInForm`). The card is
/// blank at the start, the username is written on it as it is typed, and it is stamped at the
/// end. While a keyboard is up on a short screen the card steps aside for the fields.
struct PassportSignUpView: View {
    @Bindable var flow: PassportFlow
    var onDone: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    /// The heading's and the form's heights, for `showsHeading` (the heading's is kept while it
    /// steps aside, so the choice holds).
    @State private var headingHeight: CGFloat = 0
    @State private var formHeight: CGFloat = 0
    /// The scroll view's height over the keyboard (`visibleRoom`).
    @State private var room: CGFloat = 0

    var body: some View {
        GeometryReader { proxy in
            // The page is the room over the keyboard: the reader keeps the sheet's full height
            // with the keyboard up, which left the card and the heading above the visible part.
            let height = room > 0 ? min(room, proxy.size.height) : proxy.size.height
            let isShort = height < 560
            ScrollViewReader { scroll in
                ScrollView {
                    VStack(spacing: 0) {
                        // With no card over it (a field is open on a short screen), the heading
                        // sits with the form over the keyboard instead of alone at the top.
                        if flow.stage == .print || !showsCard(isShort: isShort) { Spacer(minLength: 0) }
                        if showsCard(isShort: isShort) {
                            PassportSignUpCard(flow: flow, width: PassportCardMetrics.width(in: proxy.size.width) * (isShort ? 0.8 : 1))
                                .padding(.top, isShort ? Spacing.m : Spacing.xl)
                                .transition(.opacity.combined(with: .scale(scale: 0.96)))
                        }
                        if flow.stage != .print {
                            if showsHeading(isShort: isShort) {
                                heading
                                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { headingHeight = $0 }
                                    .padding(.top, isShort ? Spacing.l : Spacing.xl)
                                    .transition(.opacity)
                            }
                            // The start's buttons sit low, in one hand's reach; an open field
                            // rises with the keyboard and the room above it closes.
                            if showsCard(isShort: isShort) {
                                Spacer(minLength: Spacing.xl)
                            } else {
                                Color.clear.frame(height: Spacing.xl)
                            }
                            PassportSignInForm(flow: flow, place: .sheet, scroll: scroll, room: room)
                                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { formHeight = $0 }
                                .padding(.bottom, Spacing.m)
                        }
                        if flow.stage == .print { Spacer(minLength: 0) }
                    }
                    .padding(.horizontal, Spacing.xl)
                    .passportColumn()
                    .frame(maxWidth: .infinity, minHeight: height, alignment: .top)
                    .animation(reduceMotion ? IntroMotion.crossfade : .spring(duration: FixedChoices.passportPrintRise, bounce: 0.1), value: flow.stage)
                    .animation(reduceMotion ? IntroMotion.crossfade : Motion.reveal, value: isShort)
                }
                .scrollBounceBehavior(.basedOnSize)
                .scrollDismissesKeyboard(.interactively)
                .visibleRoom($room)
                #if DEBUG
                .onScrollGeometryChange(for: [CGFloat].self) { g in
                    [g.contentOffset.y, g.contentSize.height, g.containerSize.height, g.contentInsets.top, g.contentInsets.bottom].map { $0.rounded() }
                } action: { _, v in
                    PassportScrollTrace.shared.log("geo off=\(v[0]) content=\(v[1]) box=\(v[2]) inT=\(v[3]) inB=\(v[4]) short=\(isShort) head=\(showsHeading(isShort: isShort)) phase=\(flow.formPhase)")
                }
                #endif
            }
        }
        #if DEBUG
        .overlay(alignment: .topLeading) { PassportScrollTraceView() }
        #endif
        .paperSheet()
        .sheetTitle("") { EmptyView() } trailing: {
            HStack(spacing: 0) {
                MusicToggle(on: .paper)
                SheetDone(onDone: onDone)
            }
        }
    }

    /// The card shows at the start and on the print; on the email and profile parts too where it
    /// fits over the keyboard. At the accessibility text sizes the fields come first.
    private func showsCard(isShort: Bool) -> Bool {
        if flow.stage == .print { return true }
        if typeSize.isAccessibilitySize { return false }
        return flow.formPhase == .start || !isShort
    }

    /// The heading steps aside while a field is open and it would not fit over the keyboard with
    /// the form (the Duo's outer screen, the iPhone SE): a heading cut in half under the sheet's
    /// header read as broken (keyboard pass, 2026-12-05). It comes back with the keyboard down.
    private func showsHeading(isShort: Bool) -> Bool {
        guard flow.formPhase.isEngaged, room > 0, headingHeight > 0 else { return true }
        let top = isShort ? Spacing.l : Spacing.xl
        return top + headingHeight + Spacing.xl + formHeight + Spacing.m <= room
    }

    /// "Messages" and what it is, as the intro's step says it; "Your Profile" once the account
    /// is in. The words change in place, as one heading.
    private var heading: some View {
        let isProfile = flow.stage == .handle || flow.stage == .name
        return VStack(spacing: Spacing.s) {
            Text(isProfile ? "Your Profile" : "Messages")
                .font(.system(.largeTitle, design: .serif).weight(.semibold))
                .foregroundStyle(Style.ink)
                .contentTransition(.opacity)
                .accessibilityAddTraits(.isHeader)
            if !isProfile {
                Text("Message friends who use Plain.")
                    .font(.subheadline)
                    .foregroundStyle(Style.inkSecondary)
                    .transition(.opacity)
            }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .accessibilityIdentifier("passportHeading")
    }
}

/// The sign-up's card: blank at the start, the username written on it as it is typed, and on the
/// print, the card rising with the username, its member line and number arriving, and the stamp
/// landing. The sheet shows it over the form; the intro's step shows it where the fields were.
struct PassportSignUpCard: View {
    var flow: PassportFlow
    var width: CGFloat

    @State private var print = PrintState()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// The print's steps, in order.
    struct PrintState: Equatable {
        var showsDetails = false
        var stamp: Double = 0
        var isDone = false
    }

    var body: some View {
        PassportCardFront(face: face, width: max(160, width), showsSheen: flow.stage == .print && print.isDone)
            .onTapGesture { if flow.stage == .print { land() } }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(label)
            .accessibilityHidden(flow.formPhase == .start || flow.formPhase == .email || flow.formPhase == .code)
            .accessibilityIdentifier("passportSignUpCard")
            // The print's motion lives and dies with its stage: nothing of it plays elsewhere.
            .task(id: flow.stage == .print) {
                guard flow.stage == .print else { return }
                await runPrint()
            }
    }

    private var face: PassportCardFace {
        switch flow.stage {
        case .handle:
            // The field below holds the caret; the card only shows what is written.
            return PassportCardFace(handle: flow.handleText)
        case .name:
            // A returning account: its card already carries its username.
            return PassportCardFace(handle: flow.account?.handle ?? "")
        case .print:
            let handle = flow.account?.handle ?? flow.handleText
            var face = PassportCardFace(handle: handle, stamp: print.stamp, isWriting: !print.showsDetails)
            if print.showsDetails, let account = flow.account {
                face.memberSince = PassportCardText.memberSince(account.createdAt)
                face.number = PassportCardText.number(account.memberNumber)
            }
            return face
        default:
            return PassportCardFace()
        }
    }

    private var label: String {
        switch flow.stage {
        case .handle where !flow.handleText.isEmpty: "Your card, @\(flow.handleText)"
        case .name: "Your card, @\(flow.account?.handle ?? "")"
        case .print: "Your card, @\(flow.account?.handle ?? flow.handleText)"
        default: "Your card"
        }
    }

    /// The print, once and with no tap: the card rises with the username already written, the
    /// member line and number arrive, the stamp lands with one `tap`, and after a moment the
    /// flow goes on by itself. A tap on the card lands the stamp at once.
    private func runPrint() async {
        let interval = Signposts.signposter.beginAnimationInterval(Signposts.passportPrint)
        defer { Signposts.signposter.endInterval(Signposts.passportPrint, interval) }
        print = PrintState()
        if reduceMotion {
            land()
        } else {
            try? await Task.sleep(for: .seconds(FixedChoices.passportPrintRise))
            guard !print.isDone, !Task.isCancelled else { return await hold() }
            withAnimation(Motion.reflow) { print.showsDetails = true }
            try? await Task.sleep(for: .seconds(FixedChoices.passportPrintStampDelay))
            guard !print.isDone, !Task.isCancelled else { return await hold() }
            land()
        }
        await hold()
    }

    /// The landed card stays a moment, then the flow goes on (Messages, or the intro's next step).
    private func hold() async {
        guard !Task.isCancelled else { return }
        try? await Task.sleep(for: .seconds(FixedChoices.passportPrintHold))
        guard !Task.isCancelled, flow.stage == .print else { return }
        flow.finishPrint()
    }

    /// The stamp comes down and is pressed in.
    private func land() {
        guard flow.stage == .print, !print.isDone else { return }
        print.isDone = true
        withAnimation(reduceMotion ? IntroMotion.crossfade : .spring(duration: 0.32, bounce: 0.12)) {
            print.showsDetails = true
            print.stamp = 1
        }
        Haptic.tap.play()
        flow.stamped()
        UIAccessibility.post(notification: .announcement, argument: "You're in")
    }
}

// MARK: - Fields

enum PassportFieldRing { case rest, good, problem }

extension View {
    /// A field on a lifted paper card, with a ring that shows its state: a hairline at rest, the
    /// accent when it is good, red when it must change.
    func passportField(ring: PassportFieldRing) -> some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        let color: Color = switch ring {
        case .rest: Style.hairline
        case .good: Style.accent
        case .problem: Style.destructive
        }
        return padding(.horizontal, Spacing.l)
            .frame(minHeight: 56)
            .background(Style.card, in: shape)
            .overlay { shape.strokeBorder(color, lineWidth: ring == .rest ? 1 : 1.5) }
            .animation(Motion.quick, value: ring)
    }
}

#endif
