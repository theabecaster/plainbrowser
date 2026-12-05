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

/// Signing in and signing up on one sheet of paper
/// (docs/research/messages.md §7, docs/research/messages-placement.md §5): the card stays on
/// screen from the offer to the print, so the account is one object being filled in. Blank on
/// the offer; the handle is written on it as it is typed; the print stamps it.
struct PassportSignUpView: View {
    @Bindable var flow: PassportFlow
    var onDone: () -> Void

    @State private var print = PrintState()
    @State private var printTask: Task<Void, Never>?
    /// The passkey button's height as drawn: Apple's button beside it takes it too.
    @State private var buttonHeight: CGFloat = 50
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
                    PassportCardFront(face: face, width: cardWidth, showsSheen: flow.stage == .print && print.isDone)
                        .padding(.top, isShort ? Spacing.m : Spacing.xl)
                        .onTapGesture { if flow.stage == .print { finishPrintMotion() } }
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(cardLabel)
                        .accessibilityIdentifier("passportSignUpCard")
                    panel
                        .padding(.horizontal, Spacing.xl)
                        .padding(.top, isShort ? Spacing.l : Spacing.xl)
                        .passportColumn()
                    if flow.stage == .print { Spacer(minLength: 0) }
                }
                .frame(maxWidth: .infinity, minHeight: proxy.size.height, alignment: .top)
                .animation(reduceMotion ? IntroMotion.crossfade : .spring(duration: FixedChoices.passportPrintRise, bounce: 0.1), value: flow.stage)
            }
            .scrollBounceBehavior(.basedOnSize)
            .scrollDismissesKeyboard(.interactively)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { footer }
        .paperSheet()
        .sheetTitle(title) { leading } trailing: {
            HStack(spacing: 0) {
                IntroMusicGlyphs(on: .paper)
                SheetDone(onDone: onDone)
            }
        }
        .onChange(of: flow.stage) { _, stage in
            // The print's motion lives and dies with its stage: nothing of it plays elsewhere.
            printTask?.cancel()
            printTask = stage == .print ? Task { await runPrint() } : nil
        }
        .onDisappear { printTask?.cancel() }
        .confirmationDialog("No passkey was used.", isPresented: $flow.asksAboutPasskey, titleVisibility: .visible) {
            Button("Create Passkey") { Task { await flow.createPasskey() } }
            Button("Use Another Device") { Task { await flow.useAnotherDevice() } }
            Button("Cancel", role: .cancel) {}
        }
    }

    private var title: String {
        switch flow.stage {
        case .invite: "Invite"
        case .handle: "Handle"
        default: "Passport"
        }
    }

    @ViewBuilder private var leading: some View {
        if flow.stage == .invite {
            Button { flow.cancelInvite() } label: {
                Label("Back", systemImage: "chevron.backward").labelStyle(.iconOnly)
            }
            .buttonStyle(SheetHeaderButtonStyle(font: .body.weight(.semibold), alignment: .leading))
            .accessibilityIdentifier("passportInviteBack")
        }
    }

    /// The card is smaller while a keyboard is up, so the field and its button stay above it.
    private func cardScale(isShort: Bool) -> CGFloat {
        switch flow.stage {
        case .invite, .handle: isShort ? 0.6 : 0.78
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
            var face = PassportCardFace(handle: String(handle.prefix(print.typed)), stamp: print.stamp, isWriting: !print.showsDetails)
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
        case .handle where !flow.handleText.isEmpty: "Passport, @\(flow.handleText)"
        case .print: "Passport, @\(flow.account?.handle ?? "")"
        default: "Passport"
        }
    }

    // MARK: Panels

    @ViewBuilder private var panel: some View {
        switch flow.stage {
        case .offer: offer.transition(.opacity)
        case .invite: invite.transition(.opacity)
        case .handle: handle.transition(.opacity)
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
            Text(flow.offerLine)
                .font(.body)
                .foregroundStyle(Style.ink)
                .contentTransition(.opacity)
                .animation(Motion.quick, value: flow.offerLine)
                .accessibilityIdentifier("passportOfferLine")
            Label("End-to-end encrypted.", systemImage: "lock.fill")
                .font(.subheadline)
                .foregroundStyle(Style.inkSecondary)
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
    }

    private var invite: some View {
        VStack(spacing: Spacing.m) {
            HStack(spacing: Spacing.s) {
                TextField("Invite link or code", text: Binding(get: { flow.inviteText }, set: { flow.setInviteText($0) }))
                    .font(.system(.title3, design: .monospaced).weight(.medium))
                    .textInputAutocapitalization(.characters)
                    .autocorrectionDisabled()
                    .keyboardType(.asciiCapable)
                    .submitLabel(.continue)
                    .onSubmit { Task { await flow.submitInvite() } }
                    .accessibilityIdentifier("passportInviteField")
                // The system's paste control: no prompt, and it takes the whole link or the code.
                PasteButton(payloadType: String.self) { strings in
                    guard let first = strings.first else { return }
                    Task { @MainActor in flow.setInviteText(first) }
                }
                .labelStyle(.iconOnly)
                .buttonBorderShape(.capsule)
                .tint(IntroStyle.action)
            }
            .passportField(ring: flow.failure == .inviteInvalid ? .problem : .rest)
            PassportLine(text: flow.failure?.line, isProblem: flow.failure == .inviteInvalid)
        }
    }

    private var handle: some View {
        VStack(spacing: Spacing.m) {
            HStack(spacing: 2) {
                Text("@").foregroundStyle(Style.inkSecondary)
                HandleField(text: Binding(get: { flow.handleText }, set: { flow.setHandleText($0) })) {
                    Task { await flow.setHandle() }
                }
                HandleMark(status: flow.handleStatus)
            }
            .font(.system(.title2, design: .serif).weight(.semibold))
            .passportField(ring: handleRing)
            PassportLine(text: flow.handleStatus.line ?? flow.failure?.line, isProblem: flow.handleStatus.isUnavailable)
                .onTapGesture { if case .failed = flow.handleStatus { flow.retryHandleCheck() } }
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
                PassportLine(text: flow.failure?.line)
                // Apple's own control, as the intro's Messages step shows it (black by day, white
                // by night), as tall as the passkey button under it.
                AppleContinueButton(busy: flow.busy == .apple, identifier: "passportContinueWithApple") {
                    Task { await flow.continueWithApple() }
                }
                .frame(maxWidth: .infinity, minHeight: buttonHeight, maxHeight: buttonHeight)
                Button { Task { await flow.usePasskey() } } label: {
                    PassportButtonLabel(title: "Use a Passkey", systemImage: "person.badge.key.fill", isBusy: flow.busy == .passkey)
                }
                // The intro's Messages step offers the same two ways in the same looks.
                .passportMainButton()
                .onGeometryChange(for: CGFloat.self, of: { $0.size.height }, action: { buttonHeight = $0 })
                .accessibilityIdentifier("passportUsePasskey")
                if flow.canUseDevelopmentSignIn {
                    Button("Test Sign-In") { Task { await flow.signInForDevelopment() } }
                        .font(.footnote)
                        .foregroundStyle(Style.inkSecondary)
                        .frame(minHeight: Metrics.tapTarget)
                        .accessibilityIdentifier("passportTestSignIn")
                }
            case .invite:
                Button { Task { await flow.submitInvite() } } label: {
                    PassportButtonLabel(title: "Continue", isBusy: flow.busy == .invite)
                }
                .passportMainButton()
                .disabled(!flow.canSubmitInvite)
                .accessibilityIdentifier("passportInviteContinue")
            case .handle:
                Button { Task { await flow.setHandle() } } label: {
                    PassportButtonLabel(title: "Continue", isBusy: flow.busy == .handle)
                }
                .passportMainButton()
                .disabled(!flow.canSetHandle)
                .accessibilityIdentifier("passportHandleContinue")
            case .print:
                // "Continue", not a second "Done": the header's Done closes the Passport, this goes on to it.
                Button { flow.finishPrint() } label: { PassportButtonLabel(title: "Continue") }
                    .passportMainButton()
                    .accessibilityIdentifier("passportPrintDone")
            default:
                EmptyView()
            }
        }
        .disabled(flow.busy != nil)
        .padding(.horizontal, Spacing.xl)
        .padding(.top, Spacing.s)
        .padding(.bottom, Spacing.m)
        .passportColumn()
        // Paper under the buttons: at the large text sizes the words above scroll beneath
        // them, and must not show through (as the conversation's composer does).
        .background { PaperBackground().ignoresSafeArea(edges: .bottom) }
        .animation(reduceMotion ? IntroMotion.crossfade : Motion.reflow, value: flow.stage)
    }

    // MARK: The print

    /// The print, once: the card rises, the handle types itself, the member line and number
    /// arrive, the stamp lands with one `tap`. A tap on the card ends it at its end state.
    private func runPrint() async {
        let handle = flow.account?.handle ?? flow.handleText
        let interval = Signposts.signposter.beginAnimationInterval(Signposts.passportPrint)
        defer { Signposts.signposter.endInterval(Signposts.passportPrint, interval) }
        print = PrintState()
        guard !reduceMotion else {
            finishPrintMotion()
            return
        }
        try? await Task.sleep(for: .seconds(FixedChoices.passportPrintRise))
        for count in 1...max(1, handle.count) {
            guard !print.isDone, !Task.isCancelled else { return }
            print.typed = count
            try? await Task.sleep(for: .seconds(FixedChoices.passportPrintLetter))
        }
        guard !print.isDone, !Task.isCancelled else { return }
        withAnimation(Motion.reflow) { print.showsDetails = true }
        try? await Task.sleep(for: .seconds(FixedChoices.passportPrintStampDelay))
        guard !print.isDone, !Task.isCancelled else { return }
        land()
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
        UIAccessibility.post(notification: .announcement, argument: "Passport ready")
    }

    private func finishPrintMotion() {
        guard !print.isDone else { return }
        land()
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

/// The handle's field: focused as it appears, lowercase, no suggestions.
private struct HandleField: View {
    @Binding var text: String
    var onSubmit: () -> Void
    @FocusState private var isFocused: Bool

    var body: some View {
        TextField("handle", text: $text)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .keyboardType(.asciiCapable)
            .textContentType(.username)
            .submitLabel(.continue)
            .focused($isFocused)
            .onSubmit(onSubmit)
            .onAppear { isFocused = true }
            .accessibilityLabel("Handle")
            .accessibilityIdentifier("passportHandleField")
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
