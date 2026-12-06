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

/// Signing in and signing up on one sheet of paper (docs/research/messages-signin-flow.md): the
/// offer, Continue with Email's two steps, the profile (name and username) and the print. The
/// card shows on the offer, the profile and the print: blank on the offer, the username written
/// on it as it is typed, stamped at the end. The email steps are fields only.
struct PassportSignUpView: View {
    @Bindable var flow: PassportFlow
    var onDone: () -> Void

    @State private var print = PrintState()
    @State private var printTask: Task<Void, Never>?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize

    /// The print's steps, in order.
    struct PrintState: Equatable {
        var typed = 0
        var showsDetails = false
        var stamp: Double = 0
        var isDone = false
    }

    var body: some View {
        GeometryReader { proxy in
            let isShort = proxy.size.height < 560
            let cardWidth = PassportCardMetrics.width(in: proxy.size.width) * cardScale(isShort: isShort)
            ScrollView {
                VStack(spacing: 0) {
                    if flow.stage == .print { Spacer(minLength: 0) }
                    if showsCard(isShort: isShort) {
                        PassportCardFront(face: face, width: cardWidth, showsSheen: flow.stage == .print && print.isDone)
                            .padding(.top, isShort ? Spacing.m : Spacing.xl)
                            .onTapGesture { if flow.stage == .print { finishPrintMotion() } }
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel(cardLabel)
                            .accessibilityHidden(flow.stage == .offer)
                            .accessibilityIdentifier("passportSignUpCard")
                            .transition(.opacity.combined(with: .scale(scale: 0.96)))
                    }
                    panel
                        .padding(.horizontal, Spacing.xl)
                        .padding(.top, isShort ? Spacing.l : Spacing.xl)
                        .passportColumn()
                    // A form's buttons follow its fields, so the keyboard never puts one over a
                    // line on a short screen; the offer's stay pinned at the foot.
                    if !pinsFooter { footer.padding(.top, Spacing.s) }
                    if flow.stage == .print { Spacer(minLength: 0) }
                }
                .frame(maxWidth: .infinity, minHeight: proxy.size.height, alignment: .top)
                .animation(reduceMotion ? IntroMotion.crossfade : .spring(duration: FixedChoices.passportPrintRise, bounce: 0.1), value: flow.stage)
                .animation(reduceMotion ? IntroMotion.crossfade : Motion.reflow, value: flow.emailStep)
            }
            .scrollBounceBehavior(.basedOnSize)
            .scrollDismissesKeyboard(.interactively)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { if pinsFooter { footer } }
        .paperSheet()
        .sheetTitle(title) { leading } trailing: {
            HStack(spacing: 0) {
                MusicToggle(on: .paper)
                SheetDone(onDone: onDone)
            }
        }
        .onChange(of: flow.stage) { _, stage in
            // The print's motion lives and dies with its stage: nothing of it plays elsewhere.
            printTask?.cancel()
            printTask = stage == .print ? Task { await runPrint() } : nil
        }
        .onChange(of: flow.emailStep) { _, step in
            if step == .code, let sentTo = flow.sentTo {
                UIAccessibility.post(notification: .announcement, argument: "Code sent to \(sentTo)")
            }
        }
        .onChange(of: flow.failure) { _, failure in
            // Every failure is spoken: a VoiceOver user hears what happened and what to do.
            if let line = failure?.line { UIAccessibility.post(notification: .announcement, argument: line) }
        }
        .onChange(of: flow.busy) { _, busy in
            if busy == .code { UIAccessibility.post(notification: .announcement, argument: "Checking code") }
            if busy == .email { UIAccessibility.post(notification: .announcement, argument: "Sending code") }
        }
        .onDisappear { printTask?.cancel() }
    }

    private var title: String {
        // The email steps carry their own heading ("Continue with Email", "Check Your Email").
        flow.stage == .handle ? "Your Profile" : ""
    }

    /// The offer's buttons sit at the foot, in one hand's reach; the forms' follow their fields.
    /// At the accessibility text sizes everything is one scrolling column: a pinned foot that
    /// large would cover the words above it.
    private var pinsFooter: Bool {
        if typeSize.isAccessibilitySize { return false }
        switch flow.stage {
        case .email, .handle: return false
        default: return true
        }
    }

    @ViewBuilder private var leading: some View {
        if flow.stage == .email {
            Button {
                if flow.emailStep == .code { flow.changeEmail() } else { flow.closeEmail() }
            } label: {
                Label("Back", systemImage: "chevron.backward").labelStyle(.iconOnly)
            }
            .buttonStyle(SheetHeaderButtonStyle(font: .body.weight(.semibold), alignment: .leading))
            .accessibilityIdentifier("passportEmailBack")
        }
    }

    /// The card: on the offer, the profile and the print. The email form is only fields; on a
    /// short screen with the keyboard up, and at the accessibility text sizes, the profile's
    /// fields come first.
    private func showsCard(isShort: Bool) -> Bool {
        switch flow.stage {
        case .offer: !typeSize.isAccessibilitySize
        case .print: true
        case .handle: !typeSize.isAccessibilitySize && !isShort
        default: false
        }
    }

    /// The card is smaller while a keyboard is up, so the fields and their button stay above it.
    private func cardScale(isShort: Bool) -> CGFloat {
        switch flow.stage {
        case .handle: 0.72
        default: isShort ? 0.8 : 1
        }
    }

    private var face: PassportCardFace {
        switch flow.stage {
        case .handle:
            // The field below holds the caret; the card only shows what is written.
            return PassportCardFace(handle: flow.handleText)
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

    private var cardLabel: String {
        switch flow.stage {
        case .handle where !flow.handleText.isEmpty: "Your card, @\(flow.handleText)"
        case .print: "Your card, @\(flow.account?.handle ?? flow.handleText)"
        default: "Your card"
        }
    }

    // MARK: Panels

    @ViewBuilder private var panel: some View {
        switch flow.stage {
        case .offer: offer.transition(.opacity)
        case .email: email.transition(.opacity)
        case .handle: profile.transition(.opacity)
        case .stopped(let line):
            Text(line).font(.body).foregroundStyle(Style.ink).multilineTextAlignment(.center).transition(.opacity)
        default: EmptyView()
        }
    }

    private var offer: some View {
        VStack(spacing: Spacing.s) {
            Text("Messages")
                .font(.system(.largeTitle, design: .serif).weight(.semibold))
                .foregroundStyle(Style.ink)
                .accessibilityAddTraits(.isHeader)
            Label("Only you and your friends can read them.", systemImage: "lock.fill")
                .font(.subheadline)
                .foregroundStyle(Style.inkSecondary)
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder private var email: some View {
        switch flow.emailStep {
        case .address:
            VStack(spacing: Spacing.m) {
                Text("Continue with Email")
                    .font(.system(.title2, design: .serif).weight(.semibold))
                    .foregroundStyle(Style.ink)
                    .accessibilityAddTraits(.isHeader)
                EmailField(text: Binding(get: { flow.emailText }, set: { flow.setEmailText($0) })) {
                    Task { await flow.sendCode() }
                }
                .passportField(ring: flow.failure == .emailInvalid ? .problem : .rest)
                if let suggestion = flow.emailSuggestion {
                    Button { flow.takeEmailSuggestion() } label: {
                        Text("Did you mean **\(suggestion)**?")
                            .font(.subheadline)
                            .multilineTextAlignment(.center)
                    }
                    .foregroundStyle(Style.accent)
                    .frame(minHeight: Metrics.tapTarget)
                    .accessibilityIdentifier("passportEmailSuggestion")
                    .transition(.opacity)
                }
                PassportLine(
                    text: flow.failure?.line ?? "We'll email you a 6-digit code. No password needed.",
                    isProblem: flow.failure != nil
                )
                .accessibilityIdentifier("passportEmailLine")
            }
            .transition(.opacity)
        case .code:
            VStack(spacing: Spacing.m) {
                Text("Check Your Email")
                    .font(.system(.title2, design: .serif).weight(.semibold))
                    .foregroundStyle(Style.ink)
                    .accessibilityAddTraits(.isHeader)
                VStack(spacing: 2) {
                    Text("Enter the 6-digit code we sent to")
                        .foregroundStyle(Style.inkSecondary)
                    // The whole address, never shrunk: the place to spot a typo.
                    Text(flow.sentTo ?? flow.emailText)
                        .fontWeight(.semibold)
                        .foregroundStyle(Style.ink)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Change Email") { flow.changeEmail() }
                        .fontWeight(.semibold)
                        .foregroundStyle(Style.accent)
                        .frame(minHeight: Metrics.tapTarget)
                        .accessibilityIdentifier("passportChangeEmail")
                }
                .font(.body)
                .multilineTextAlignment(.center)
                .accessibilityIdentifier("passportCodePrompt")
                OpenMailButton()
                CodeField(text: Binding(get: { flow.codeText }, set: { flow.setCodeText($0) }), isBusy: flow.busy == .code)
                    .passportField(ring: flow.failure == .codeWrong || flow.failure == .codeExpired ? .problem : .rest)
                PassportLine(text: codeLine, isProblem: flow.failure != nil)
                    .accessibilityIdentifier("passportCodeLine")
            }
            .transition(.opacity)
        }
    }

    private var codeLine: String {
        if let line = flow.failure?.line { return line }
        return flow.codeResent
            ? "New code sent. Use the code from the newest email."
            : "No email? Check your spam folder, or resend the code."
    }

    private var profile: some View {
        VStack(spacing: Spacing.m) {
            // The keyboard opens here when Apple sent no name; else on the username.
            NameField(text: Binding(get: { flow.nameText }, set: { flow.setNameText($0) }), focusFirst: flow.nameText.isEmpty)
                .textInputAutocapitalization(.words)
                .submitLabel(.next)
                .font(.body)
                .accessibilityLabel("Name, optional")
                .accessibilityIdentifier("passportNameField")
                .passportField(ring: .rest)
            HStack(spacing: 2) {
                Text("@").foregroundStyle(Style.inkSecondary).accessibilityHidden(true)
                HandleField(text: Binding(get: { flow.handleText }, set: { flow.setHandleText($0) }), focusFirst: flow.nameText.isEmpty == false) {
                    Task { await flow.setHandle() }
                }
                HandleMark(status: flow.handleStatus)
            }
            .font(.system(.title3, design: .serif).weight(.semibold))
            .passportField(ring: handleRing)
            PassportLine(
                text: flow.handleStatus.line ?? flow.failure?.line
                    ?? (flow.handleText.isEmpty ? "Choose a username so friends can find you." : "People you message see your name and username."),
                isProblem: flow.handleStatus.isUnavailable || flow.failure != nil
            )
            .accessibilityIdentifier("passportHandleLine")
            if case .failed = flow.handleStatus {
                Button("Try Again") { flow.retryHandleCheck() }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Style.accent)
                    .frame(minHeight: Metrics.tapTarget)
                    .accessibilityIdentifier("passportHandleRetry")
            }
        }
    }

    private var handleRing: PassportFieldRing {
        if flow.handleStatus.isUnavailable { return .problem }
        return flow.handleStatus == .available ? .good : .rest
    }

    // MARK: Footer

    @ViewBuilder private var footer: some View {
        VStack(spacing: Spacing.m) {
            switch flow.stage {
            case .offer:
                // Apple's own button, the one main action; it signs in and signs up alike.
                AppleContinueButton(busy: flow.busy == .apple, identifier: "passportContinueWithApple") {
                    Task { await flow.continueWithApple() }
                }
                .frame(maxWidth: .infinity, minHeight: MessagesButtons.height, maxHeight: MessagesButtons.height)
                Button { flow.startEmail() } label: {
                    Label("Continue with Email", systemImage: "envelope")
                        .font(.body.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: Metrics.tapTarget)
                        .contentShape(.rect)
                }
                .foregroundStyle(Style.accent)
                .accessibilityIdentifier("passportContinueWithEmail")
                // What the person gets, or what went wrong: one line under both.
                PassportLine(text: flow.failure?.line ?? flow.offerLine, isProblem: flow.failure != nil)
                    .accessibilityIdentifier("passportOfferLine")
                if flow.canUseDevelopmentSignIn {
                    Button("Test Sign-In") { Task { await flow.signInForDevelopment() } }
                        .font(.footnote)
                        .foregroundStyle(Style.inkSecondary)
                        .frame(minHeight: Metrics.tapTarget)
                        .accessibilityIdentifier("passportTestSignIn")
                }
            case .email where flow.emailStep == .address:
                Button { Task { await flow.sendCode() } } label: {
                    PassportButtonLabel(title: "Send Code", isBusy: flow.busy == .email)
                }
                .passportMainButton()
                .disabled(!flow.canSendCode)
                .accessibilityLabel(flow.busy == .email ? "Sending code" : "Send Code")
                .accessibilityIdentifier("passportSendCode")
            case .email:
                Button { Task { await flow.submitCode() } } label: {
                    PassportButtonLabel(title: "Continue", isBusy: flow.busy == .code)
                }
                .passportMainButton()
                .disabled(!flow.canSubmitCode)
                .accessibilityLabel(flow.busy == .code ? "Checking code" : "Continue")
                .accessibilityIdentifier("passportCodeContinue")
                ResendButton(flow: flow)
                if flow.canUseDevelopmentSignIn {
                    Button("Fill Test Code") { Task { await flow.fillDevelopmentCode() } }
                        .font(.footnote)
                        .foregroundStyle(Style.inkSecondary)
                        .frame(minHeight: Metrics.tapTarget)
                        .accessibilityIdentifier("passportFillTestCode")
                }
            case .handle:
                Button { Task { await flow.setHandle() } } label: {
                    PassportButtonLabel(title: "Start Messaging", isBusy: flow.busy == .handle)
                }
                .passportMainButton()
                .disabled(!flow.canSetHandle)
                .accessibilityLabel(flow.busy == .handle ? "Saving" : "Start Messaging")
                .accessibilityIdentifier("passportHandleContinue")
            default:
                EmptyView()
            }
        }
        .disabled(flow.busy != nil)
        .padding(.horizontal, Spacing.xl)
        .padding(.top, Spacing.s)
        .padding(.bottom, Spacing.m)
        .passportColumn()
        .animation(reduceMotion ? IntroMotion.crossfade : Motion.reflow, value: flow.stage)
        .animation(reduceMotion ? IntroMotion.crossfade : Motion.reflow, value: flow.emailStep)
    }

    // MARK: The print

    /// The print, once and with no tap: the card rises with the username already written, the
    /// member line and number arrive, the stamp lands with one `tap`, and after a moment the
    /// sheet goes on to Messages by itself. A tap on the card lands the stamp at once.
    private func runPrint() async {
        let interval = Signposts.signposter.beginAnimationInterval(Signposts.passportPrint)
        defer { Signposts.signposter.endInterval(Signposts.passportPrint, interval) }
        print = PrintState()
        print.typed = .max
        if reduceMotion {
            finishPrintMotion()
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

    /// The landed card stays a moment, then Messages.
    private func hold() async {
        guard !Task.isCancelled else { return }
        try? await Task.sleep(for: .seconds(FixedChoices.passportPrintHold))
        guard !Task.isCancelled, flow.stage == .print else { return }
        flow.finishPrint()
    }

    /// The stamp comes down and is pressed in.
    private func land() {
        guard flow.stage == .print else { return }
        print.isDone = true
        print.typed = .max
        withAnimation(reduceMotion ? IntroMotion.crossfade : .spring(duration: 0.32, bounce: 0.12)) {
            print.showsDetails = true
            print.stamp = 1
        }
        Haptic.tap.play()
        flow.stamped()
        UIAccessibility.post(notification: .announcement, argument: "You're in")
    }

    private func finishPrintMotion() {
        guard !print.isDone else { return }
        land()
    }
}

/// Open Mail: the mail apps on this phone (Mail, Gmail, Outlook and others whose schemes Plain may
/// ask about). One app opens at once; several are offered; none hides the button.
private struct OpenMailButton: View {
    @State private var apps: [EmailRules.MailApp] = []
    @State private var choosing = false

    var body: some View {
        Group {
            if !apps.isEmpty {
                Button {
                    if apps.count == 1 { open(apps[0]) } else { choosing = true }
                } label: {
                    // One app is named ("Open Gmail"); several are a choice.
                    PassportButtonLabel(title: apps.count == 1 ? "Open \(apps[0].name)" : "Open Email App", systemImage: "envelope.open")
                }
                .passportSecondButton()
                .accessibilityIdentifier("passportOpenMail")
                .confirmationDialog("Open Email App", isPresented: $choosing, titleVisibility: .hidden) {
                    ForEach(apps) { app in Button(app.name) { open(app) } }
                }
            }
        }
        .onAppear {
            apps = EmailRules.mailApps.filter { UIApplication.shared.canOpenURL($0.url) }
        }
    }

    private func open(_ app: EmailRules.MailApp) {
        Signposts.signposter.emitEvent(Signposts.passportOpenMail)
        UIApplication.shared.open(app.url) { opened in
            if !opened {
                UIAccessibility.post(notification: .announcement, argument: "Couldn't open \(app.name). Open your email app to get the code.")
            }
        }
    }
}

/// Resend Code: off, with its countdown, for 30 seconds after a send.
private struct ResendButton: View {
    var flow: PassportFlow

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let left = max(0, Int(ceil((flow.resendAt ?? .distantPast).timeIntervalSince(context.date))))
            Button {
                Task { await flow.resendCode() }
            } label: {
                Text(left > 0 ? "Resend Code in 0:\(String(format: "%02d", left))" : "Resend Code")
                    .monospacedDigit()
                    .contentTransition(.numericText(countsDown: true))
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(left > 0 ? Style.inkSecondary : Style.accent)
            .frame(minHeight: Metrics.tapTarget)
            .disabled(left > 0 || flow.busy != nil)
            .accessibilityIdentifier("passportResendCode")
        }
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

/// The username field: focused as it appears (when the name is filled in), lowercase, no
/// suggestions.
private struct HandleField: View {
    @Binding var text: String
    var focusFirst = true
    var onSubmit: () -> Void
    @FocusState private var isFocused: Bool

    var body: some View {
        TextField("username", text: $text)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .keyboardType(.asciiCapable)
            // No `.username` content type: it raises the Passwords bar, which has nothing for a
            // username that does not exist yet.
            .submitLabel(.continue)
            .focused($isFocused)
            .onSubmit(onSubmit)
            .onAppear { if focusFirst { isFocused = true } }
            .accessibilityLabel("Username")
            .accessibilityIdentifier("passportHandleField")
    }
}

/// The profile's name: focused as it appears when it is empty (Apple sent no name).
private struct NameField: View {
    @Binding var text: String
    var focusFirst: Bool
    @FocusState private var isFocused: Bool

    var body: some View {
        TextField("Name (optional)", text: $text)
            .textContentType(.name)
            .focused($isFocused)
            .onAppear { if focusFirst { isFocused = true } }
    }
}

/// The email field: focused as it appears, the email keyboard and AutoFill.
private struct EmailField: View {
    @Binding var text: String
    var onSubmit: () -> Void
    @FocusState private var isFocused: Bool

    var body: some View {
        TextField("Email", text: $text)
            .textContentType(.emailAddress)
            .keyboardType(.emailAddress)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .submitLabel(.send)
            .font(.body)
            .focused($isFocused)
            .onSubmit(onSubmit)
            .onAppear { isFocused = true }
            .accessibilityIdentifier("passportEmailField")
    }
}

/// The code field: six digits, the number pad, and the code from Mail above the keyboard.
private struct CodeField: View {
    @Binding var text: String
    var isBusy: Bool
    @FocusState private var isFocused: Bool

    var body: some View {
        HStack {
            TextField("Code", text: $text, prompt: Text("6-digit code").font(.title3))
                .textContentType(.oneTimeCode)
                .keyboardType(.numberPad)
                .font(.system(.title2, design: .monospaced).weight(.semibold))
                .multilineTextAlignment(.center)
                .focused($isFocused)
                .onAppear { isFocused = true }
                .accessibilityLabel("Code, 6 digits")
                .accessibilityIdentifier("passportCodeField")
            if isBusy { ProgressView().controlSize(.small).accessibilityLabel("Checking code") }
        }
    }
}

/// The handle's state at the field's trailing end: checking, available, or unavailable.
private struct HandleMark: View {
    var status: PassportFlow.HandleStatus

    var body: some View {
        ZStack {
            switch status {
            case .checking:
                ProgressView().controlSize(.small).transition(.opacity)
            case .available:
                Image(systemName: "checkmark.circle.fill").foregroundStyle(Style.accent)
                    .transition(.scale(scale: 0.6).combined(with: .opacity))
                    .accessibilityLabel("Available")
            case .problem(let problem) where problem != .tooShort:
                Image(systemName: "xmark.circle.fill").foregroundStyle(Style.destructive)
                    .transition(.scale(scale: 0.6).combined(with: .opacity))
                    .accessibilityLabel("Unavailable")
            case .failed:
                Image(systemName: "arrow.clockwise").foregroundStyle(Style.inkSecondary).transition(.opacity)
                    .accessibilityLabel("Try Again")
            default:
                EmptyView()
            }
        }
        .font(.title3)
        .frame(width: 28, height: 28)
        .animation(Motion.quick, value: status)
    }
}
#endif
