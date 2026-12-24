#if os(iOS)
import BrowserCore
import DesignSystem
import Messages
import PerfSignposts
import SwiftUI
import UIKit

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
    /// One sentence for the translator: the parts between `*` are the links, in this order.
    static func text(_ environment: PassportEnvironment) -> AttributedString {
        let sentence = String(localized: "By continuing, you agree to the *Terms of Use* and *Privacy Policy*.",
                              comment: "The two parts between asterisks become links: first the Terms of Use, then the Privacy Policy")
        let urls = [environment.termsURL, environment.privacyPolicyURL]
        var line = AttributedString()
        for (index, piece) in sentence.components(separatedBy: "*").enumerated() {
            var part = AttributedString(piece)
            if index % 2 == 1, index / 2 < urls.count { part.link = urls[index / 2] }
            line += part
        }
        return line
    }
}

/// The main button's look. Disabled, its label takes the supporting ink: white on the muted
/// fill cannot be read.
private struct PassportMainButton: ViewModifier {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.passportQuiet) private var quiet

    func body(content: Content) -> some View {
        content
            .buttonStyle(.borderedProminent)
            // Under an alert, no color: the alert's material lets a bright fill under it shine
            // through, as a blue glow behind its words or its red button (`passportQuiet`).
            .tint(quiet ? Style.ink.opacity(0.14) : IntroStyle.action)
            .foregroundStyle(quiet ? Style.inkSecondary : isEnabled ? Color.white : Style.inkSecondary)
            .controlSize(.large)
            .buttonBorderShape(.capsule)
            .animation(Motion.crossfadeAnimation, value: quiet)
    }
}

extension EnvironmentValues {
    /// An alert is up over the Passport: its main buttons lose their color until it goes.
    @Entry var passportQuiet = false
}

/// A problem's words on paper: system red is 3.6:1 on the paper in light, so the light value is
/// a step deeper (6:1). The ring and the symbol keep the system red.
private let problemInk = Color(uiColor: PassportInk.problem())

/// Dynamic colors SwiftUI may resolve on its render thread: made outside the main actor, so the
/// provider is never the main actor's (a main-actor provider traps there, as the tilt's motion
/// handler did in b91).
enum PassportInk {
    nonisolated static func problem() -> UIColor {
        UIColor { @Sendable traits in
            traits.userInterfaceStyle == .dark ? .systemRed : UIColor(red: 0.72, green: 0.11, blue: 0.10, alpha: 1)
        }
    }
}

// MARK: - Sign up

/// Signing in and signing up on one sheet of paper that reveals itself in place
/// (docs/research/messages-signin-flow.md, "One page that reveals itself"): the top, the
/// heading, then the one sign-in form the intro shows too (`PassportSignInForm`). Signed out
/// there is no card, only what Messages is (`PassportSignUpArt`); once an account is in, the
/// username is written on the card as it is typed, and it is stamped at the end. While a
/// keyboard is up on a short screen the top steps aside for the fields.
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
    /// The top's content once it has stayed the same for a keyboard's rise (`showsCard`).
    @State private var settledArt: PassportFlow.Art?
    /// The last page of this screen's own (`page`).
    @State private var kept: PassportPage?
    /// The page as it was while its ink goes, when the start gives way to the profile or back
    /// (`cross`).
    @State private var held: PassportPage?
    @State private var inkShown = true
    @State private var crossing: Task<Void, Never>?
    /// Keyboards that finished rising over the page: the profile's wait ends on one (`cross`).
    @State private var keyboardsUp = 0

    /// What the page shows: the flow's own stages as they come. A stage that belongs to another
    /// screen (the Turn On card, the Passport) keeps the last one, so the page leaving in
    /// `PassportView`'s crossfade is never redrawn as something else (review round 2).
    private var page: PassportPage {
        if let held { return held }
        let live = PassportPage(flow)
        return live.isSignInPage ? live : (kept ?? live)
    }

    var body: some View {
        #if DEBUG
        let _ = SheetDragTrace.body("page")
        #endif
        GeometryReader { proxy in
            // The page is the room over the keyboard: the reader keeps the sheet's full height
            // with the keyboard up, which left the card and the heading above the visible part.
            let height = room > 0 ? min(room, proxy.size.height) : proxy.size.height
            #if DEBUG
            let _ = SheetDragTrace.body("reader")
            #endif
            let isShort = height < 560
            ScrollViewReader { scroll in
                ScrollView {
                    VStack(spacing: 0) {
                        // With no card over it (a field is open on a short screen), the heading
                        // sits with the form over the keyboard instead of alone at the top.
                        // Signed out, the conversation and the heading sit centered over the
                        // buttons, as an empty state does: no room is kept for a card.
                        if page.stage == .print || !showsCard(isShort: isShort) || page.art == .conversation { Spacer(minLength: 0) }
                        if showsCard(isShort: isShort) {
                            PassportSignUpArt(flow: flow, art: page.art, width: PassportCardMetrics.width(in: proxy.size.width) * (isShort ? 0.8 : 1))
                                .padding(.top, isShort ? Spacing.m : Spacing.xl)
                                .transition(reduceMotion ? .opacity.animation(IntroMotion.crossfade)
                                    : page.art == .card ? .opacity.combined(with: .scale(scale: 0.96)) : .opacity)
                        }
                        if page.stage != .print {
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
                            PassportSignInForm(flow: flow, place: .sheet, scroll: scroll, room: room, pinned: page)
                                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { formHeight = $0 }
                                .padding(.bottom, Spacing.m)
                        }
                        if page.stage == .print { Spacer(minLength: 0) }
                    }
                    .padding(.horizontal, Spacing.xl)
                    .passportColumn()
                    .frame(maxWidth: .infinity, minHeight: height, alignment: .top)
                    // The account is made: the flow's one celebration (docs/ui-motion.md §3). Every
                    // other stage is a part opening in place: the conversation giving its place
                    // to the card when an account arrives, the fields, the code.
                    // While the page is blank between two parts (`cross`) its new shape is taken at
                    // once: nothing moves where it can't be seen, then shows moving.
                    .animation(reduceMotion || !inkShown ? nil : page.stage == .print ? Motion.celebrate : Motion.reveal, value: page.stage)
                    .animation(reduceMotion || !inkShown ? nil : Motion.reveal, value: isShort)
                    .opacity(inkShown ? 1 : 0)
                }
                .scrollBounceBehavior(.basedOnSize)
                .scrollDismissesKeyboard(.interactively)
                .visibleRoom($room)
                .onChange(of: PassportPage(flow), initial: true) { old, live in
                    if live.isSignInPage { kept = live }
                    if old.isSignInPage, live.isSignInPage, old.part != live.part { cross(from: old, to: live) }
                }
                .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidShowNotification)) { _ in keyboardsUp += 1 }
                .task(id: page.art) {
                    let art = page.art
                    if art == .card, page.phase.isEngaged {
                        try? await Task.sleep(for: .seconds(FixedChoices.passportCardSettle))
                        guard !Task.isCancelled else { return }
                    }
                    // It arrives as any part opening in place does; under Reduce Motion the room is
                    // made at once and only the card's fade plays (`PassportSignUpArt`).
                    if reduceMotion {
                        settledArt = art
                    } else {
                        withAnimation(Motion.reveal) { settledArt = art }
                    }
                }
            }
        }
        .paperSheet()
        .sheetTitle("") { EmptyView() } trailing: {
            HStack(spacing: 0) {
                if flow.hasMusic { MusicToggle(on: .paper) }
                SheetDone(onDone: onDone)
            }
        }
    }

    /// The start (the buttons, the email and code) giving way to a new account's profile, or back:
    /// the whole page's ink goes, the page takes its new shape while it is blank, then the new
    /// page's ink comes in place. Nothing travels through anything and two pages never show at once
    /// (design lead, 2026-12-08). Interruptible: a change back before the new page is in cancels
    /// the crossing and the held page fades back.
    private func cross(from old: PassportPage, to live: PassportPage) {
        guard old.part != .print, live.part != .print else { return }
        crossing?.cancel()
        if let held, held.part == live.part {
            self.held = nil
            withAnimation(inkIn) { inkShown = true }
            return
        }
        if held == nil { held = old }
        let out = reduceMotion ? PassportMotion.stillHalf : PassportMotion.partOut
        withAnimation(.easeOut(duration: out)) { inkShown = false }
        crossing = Task { @MainActor in
            try? await Task.sleep(for: .seconds(out))
            guard !Task.isCancelled else { return }
            var blank = Transaction()
            blank.disablesAnimations = true
            withTransaction(blank) { held = nil }
            // From the start's buttons the username field takes the keyboard: the new page comes
            // once the keyboard is up and the page has its shape over it, never moving under it.
            if old.phase == .start, live.part == .profile {
                let before = room, risen = keyboardsUp
                var waited: TimeInterval = 0
                // The room changes on a page sheet; a form sheet (iPad) moves instead, and only
                // the keyboard's own "up" says it is done.
                while room == before, keyboardsUp == risen, waited < FixedChoices.passportKeyboardWait {
                    try? await Task.sleep(for: .milliseconds(30))
                    waited += 0.03
                }
                try? await Task.sleep(for: .milliseconds(60))
                guard !Task.isCancelled else { return }
            }
            withAnimation(inkIn) { inkShown = true }
        }
    }

    private var inkIn: Animation { reduceMotion ? .easeIn(duration: PassportMotion.stillHalf) : Motion.reveal }

    /// The card shows at the start and on the print; on the email and profile parts too where it
    /// fits over the keyboard. At the accessibility text sizes the fields come first.
    private func showsCard(isShort: Bool) -> Bool {
        if page.stage == .print { return true }
        if typeSize.isAccessibilitySize { return false }
        // A new account's card arrives with the username field and its keyboard: it waits for
        // the keyboard to settle, so it never shows for a moment only to step aside (`artSettled`).
        if page.art == .card, page.phase.isEngaged, settledArt != .card { return false }
        return page.phase == .start || !isShort
    }

    /// The heading steps aside while a field is open and it would not fit over the keyboard with
    /// the form (the Duo's outer screen, the iPhone SE): a heading cut in half under the sheet's
    /// header read as broken (keyboard pass, 2026-12-05). It comes back with the keyboard down.
    private func showsHeading(isShort: Bool) -> Bool {
        guard page.phase.isEngaged, room > 0, headingHeight > 0 else { return true }
        let top = isShort ? Spacing.l : Spacing.xl
        return top + headingHeight + Spacing.xl + formHeight + Spacing.m <= room
    }

    /// "Messages" and what it is, as the intro's step says it; "Your Profile" once the account
    /// is in. The words change in place, as one heading.
    private var heading: some View {
        let isProfile = page.stage == .handle || page.stage == .name
        return VStack(spacing: Spacing.s) {
            // One heading whose words change: the old words go before the new ones come, never
            // one over the other while the page moves (`PassportMotion.swap`).
            Text(isProfile ? "Your Profile" : "Messages")
                .font(.system(.largeTitle, design: .serif).weight(.semibold))
                .foregroundStyle(Style.ink)
                .id(isProfile)
                .transition(PassportMotion.swap(reduceMotion: reduceMotion))
                .accessibilityAddTraits(.isHeader)
            if !isProfile {
                Text(PassportWords.accountLine)
                    .font(.subheadline)
                    .foregroundStyle(Style.inkSecondary)
                    .transition(PassportMotion.swap(reduceMotion: reduceMotion))
            }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .accessibilityIdentifier("passportHeading")
    }
}

/// One moment of the sign-in page: the stage, the form's part and the top's content.
struct PassportPage: Equatable {
    var stage: PassportFlow.Stage
    var phase: PassportFlow.FormPhase
    var art: PassportFlow.Art

    @MainActor init(_ flow: PassportFlow) {
        stage = flow.stage
        phase = flow.formPhase
        art = flow.art
    }

    /// A stage the sign-in page shows itself; the Turn On card and the Passport are other screens.
    var isSignInPage: Bool { stage != .notifications && stage != .home }

    /// The page's shape: the start (buttons, email, code), a new account's profile, the print.
    enum Part { case start, profile, print }

    var part: Part {
        switch stage {
        case .handle, .name: .profile
        case .print: .print
        default: .start
        }
    }
}

/// The Passport's crossings: a leaving part's ink goes first, then the arriving one fades in as it
/// clears (docs/ui-motion.md §4.2, "two texts never show at once"). Reduce Motion: `still`.
enum PassportMotion {
    /// How long a leaving part's ink takes to go (s).
    static let partOut: TimeInterval = 0.15

    /// A layout change or a scroll the app makes: none under Reduce Motion, where it snaps
    /// (docs/ui-motion.md §4.4: a crossfade's curve would still move the content).
    static func layout(reduceMotion: Bool) -> Animation? { reduceMotion ? nil : Motion.reflow }

    static func swap(reduceMotion: Bool) -> AnyTransition {
        reduceMotion ? still : .asymmetric(
            insertion: .opacity.animation(Motion.reveal.delay(partOut)),
            removal: .opacity.animation(.easeOut(duration: partOut))
        )
    }

    /// Reduce Motion: the same order in plain fades, nothing moves (docs/ui-motion.md §4.4): the
    /// old words go in half the crossfade, then the new ones come in the other half.
    static var still: AnyTransition {
        .asymmetric(
            insertion: .opacity.animation(.easeIn(duration: stillHalf).delay(stillHalf)),
            removal: .opacity.animation(.easeOut(duration: stillHalf))
        )
    }

    static let stillHalf: TimeInterval = 0.1
}

/// The top of the sign-in page, one place with two contents (`PassportFlow.art`): signed out, a
/// short conversation that says what Messages is (the intro's Messages step shows the same one);
/// once an account is in, the card its username is written on. The account arriving crossfades
/// one into the other where they stand while the place grows to the card's height
/// (`Motion.reveal`, from `PassportSignUpView`); signed out again, the card goes the same way.
struct PassportSignUpArt: View {
    var flow: PassportFlow
    /// `flow.art`, passed as a value: a copy leaving the page keeps what it showed (the
    /// conversation going as an account arrives is never redrawn as the card).
    var art: PassportFlow.Art
    var width: CGFloat

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            switch art {
            case .card:
                PassportSignUpCard(flow: flow, width: width)
                    // Reduce Motion: the fade alone, its own, while the room is made at once.
                    .transition(reduceMotion ? .opacity.animation(IntroMotion.crossfade) : .opacity.combined(with: .scale(scale: 0.96)))
            case .conversation:
                MessagesConversation()
                    .padding(.horizontal, Spacing.s)
                    .transition(PassportMotion.swap(reduceMotion: reduceMotion))
            }
        }
        .frame(maxWidth: .infinity)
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
            .overlay(alignment: .topLeading) { if PassportFlipProbe.isEnabled { PassportFlipProbeLabel() } }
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
        case .home, .notifications:
            // Signed in: the account's own card while this page crossfades to the Passport
            // (`PassportView.shown`) or hands over to the Turn On card.
            if let account = flow.account { return PassportCardFace(account) }
            return PassportCardFace()
        default:
            return PassportCardFace()
        }
    }

    private var label: String {
        switch flow.stage {
        case .handle where !flow.handleText.isEmpty: String(localized: "Your card, @\(flow.handleText)")
        case .name: String(localized: "Your card, @\(flow.account?.handle ?? "")")
        case .print: String(localized: "Your card, @\(flow.account?.handle ?? flow.handleText)")
        default: String(localized: "Your card")
        }
    }

    /// The print, once and with no tap: the card rises with the username already written, the
    /// member line and number arrive, the stamp lands with one `tap`, and after a moment the
    /// flow goes on by itself. A tap on the card lands the stamp at once.
    private func runPrint() async {
        let interval = Signposts.signposter.beginAnimationInterval(Signposts.passportPrint)
        defer { Signposts.signposter.endInterval(Signposts.passportPrint, interval) }
        PassportFlipProbe.shared.window(.print, seconds: 2.5)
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
        // Pressed in, no second bounce: the card's rise was the flow's one celebration.
        withAnimation(reduceMotion ? IntroMotion.crossfade : Motion.content) {
            print.showsDetails = true
            print.stamp = 1
        }
        Haptic.tap.play()
        flow.stamped()
        UIAccessibility.post(notification: .announcement, argument: String(localized: "You're in"))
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
