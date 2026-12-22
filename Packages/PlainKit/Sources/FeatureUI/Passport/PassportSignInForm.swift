#if os(iOS)
import BrowserCore
import DesignSystem
import Messages
import PerfSignposts
import SwiftUI

// The one sign-in page (docs/research/messages-signin-flow.md, "One page that reveals itself"):
// Continue with Apple on top, a quieter Continue with Email under it that opens into the email
// field in place, the code under the address, then the profile. The Passport's sheet and the
// intro's Message step show this same view, so they never drift apart.

/// Where the form is: the Passport's sheet, or the intro's Messages step. Only the names the UI
/// tests find, the offer's own line and the intro's Not Now differ; the look and words are one.
enum PassportFormPlace {
    case sheet
    /// - Parameters:
    ///   - notNow: the step's Not Now, under the form.
    ///   - finished: Continue, when the step finds an account already signed in.
    case intro(notNow: () -> Void, finished: () -> Void)

    var isIntro: Bool {
        if case .intro = self { true } else { false }
    }

    var appleID: String { isIntro ? "introMessagesApple" : "passportContinueWithApple" }
    var emailID: String { isIntro ? "introMessagesEmail" : "passportContinueWithEmail" }
    var lineID: String { isIntro ? "introMessagesLine" : "passportOfferLine" }
}

/// The fields of the form, for the keyboard's focus.
enum PassportFormField: Hashable {
    case email, code, name, handle
}

/// The parts the scroll view keeps above the keyboard: the active field with its line and the
/// controls under it.
private enum PassportFormAnchor: Hashable {
    case email, code
    /// The username row (kept in view with the name over it), the username's line and the name
    /// step's line.
    case handle, handleLine, nameLine
    /// The form's foot, under its last control (the intro's Not Now): kept in view whenever the
    /// whole form fits over the keyboard, so nothing it offers hides under the keys.
    case end
}

/// The form's height and the room its scroll view has over the keyboard, read when the scroll
/// runs (after the keyboard's rise), not when the focus changed.
@MainActor private final class PassportFormFit {
    var height: CGFloat = 0
    var room: CGFloat = 0
    var fits: Bool { room > 0 && height > 0 && height <= room }
    /// The scroll waiting for the keyboard: a newer one (another field, the form growing)
    /// replaces it, and the keyboard going down cancels it.
    var pending: Task<Void, Never>?
    /// Each field's top in the form: where the whole form doesn't fit, the part from the open
    /// field to the form's end may (the intro's code, with Not Now under it).
    var tops: [PassportFormField: CGFloat] = [:]
    /// Each anchor's bottom in the form (the open field's line and controls).
    var bottoms: [PassportFormAnchor: CGFloat] = [:]
    /// From `field`'s top to `anchor`'s bottom fits under a margin: the field can sit at the top.
    func controlsFit(from field: PassportFormField, to anchor: PassportFormAnchor) -> Bool {
        guard room > 0, let top = tops[field], let bottom = bottoms[anchor] else { return false }
        return bottom - top + Spacing.m <= room
    }
    /// The part from `field` to the form's end fits over the keyboard, with a margin over it.
    func tailFits(from field: PassportFormField) -> Bool {
        guard room > 0, height > 0, let top = tops[field] else { return false }
        return height - top + Spacing.m <= room
    }
}

/// Where the open field's top is, a margin above it: the scroll's target when the form doesn't
/// fit but the field and all under it do.
private struct FieldTop: Hashable {
    let field: PassportFormField
}

private let passportFormSpace = "passportForm"

private extension View {
    /// Records this anchor's bottom in the form (`PassportFormFit.bottoms`).
    func formBottom(of anchor: PassportFormAnchor, in fit: PassportFormFit) -> some View {
        onGeometryChange(for: CGFloat.self) { $0.frame(in: .named(passportFormSpace)).maxY } action: { fit.bottoms[anchor] = $0 }
    }

    /// Records this field's top in the form (`PassportFormFit.tops`).
    func formTop(of field: PassportFormField, in fit: PassportFormFit) -> some View {
        onGeometryChange(for: CGFloat.self) { $0.frame(in: .named(passportFormSpace)).minY } action: { fit.tops[field] = $0 }
            .overlay(alignment: .top) {
                Color.clear.frame(height: 1)
                    .alignmentGuide(.top) { $0[.top] + Spacing.m }
                    .accessibilityHidden(true)
                    .id(FieldTop(field: field))
            }
    }
}

struct PassportSignInForm: View {
    @Bindable var flow: PassportFlow
    var place: PassportFormPlace
    /// The scroll view the form is in: the active part is scrolled clear of the keyboard.
    var scroll: ScrollViewProxy?
    /// The scroll view's visible height (with the keyboard up, what is left over it): where the
    /// whole form fits, all of it is kept in view, else the active field and what follows it.
    var room: CGFloat = 0
    /// The intro's Not Now went out of sight, or came back (`hidesNotNow`): the intro shows one in its
    /// top row meanwhile.
    var notNowHidden: ((Bool) -> Void)?
    /// The sheet's page as it shows it (`PassportSignUpView.page`): the form follows it, not the
    /// flow, while the page leaves for another screen. Nil (the intro): the flow.
    var pinned: PassportPage?

    @FocusState private var focus: PassportFormField?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var width: CGFloat = 0
    @State private var confirmsNewAccount = false
    @State private var confirmsStartFresh = false
    /// Its question, while up: Plain's own question at the accessibility sizes (`AccessibleQuestion`).
    @State private var startFreshAsAlert: Bool?
    @State private var showsJoinCode = false
    private var isPad: Bool { UIDevice.current.userInterfaceIdiom == .pad }
    @State private var fit = PassportFormFit()
    /// Room under the form so the open field can sit at the top of the room (`keepInView`).
    @State private var slack: CGFloat = 0
    /// Not Now steps out of sight while a field is open and it can't be whole over the keyboard
    /// (the accessibility sizes): it is never half under the keys. Its room stays, so nothing
    /// moves; the intro's top row has the way out meanwhile, and it is back with the keyboard down.
    @State private var hidesNotNow = false
    /// Continue with Apple steps out of sight while a field is open and the whole form can't be in
    /// view over the keyboard: the field goes to the top and Apple is never left half under the
    /// sheet's header or the dawn window, whatever the scroll lands on. Its room stays, so nothing
    /// moves, and it is back with the keyboard down (ui-polish-2, 2026-12-06).
    @State private var hidesApple = false

    private var phase: PassportFlow.FormPhase { pinned?.phase ?? flow.formPhase }
    private var stage: PassportFlow.Stage { pinned?.stage ?? flow.stage }
    private var reveal: Animation { reduceMotion ? IntroMotion.crossfade : Motion.reveal }
    /// The form's parts opening and closing. Reduce Motion: none, everything is at its place at
    /// once and only the parts' fades run (docs/ui-motion.md §4.4).
    private var layout: Animation? { reduceMotion ? nil : Motion.reveal }
    /// A part's contents swapping in place (the email row, Send and its progress, the code's
    /// links). Reduce Motion: `PassportMotion.still`, since the layout no longer animates them.
    private var fade: AnyTransition { reduceMotion ? PassportMotion.still : .opacity }
    /// A part arriving opens its room and fades in a little below its place; leaving, it fades.
    /// Under Reduce Motion only the fade.
    /// The leaving part's ink goes first (`PassportMotion.partOut`) and the arriving one fades in
    /// as it clears, so two parts' words never show over each other (docs/ui-motion.md §4.2:
    /// the start's buttons giving way to a new account's name and username).
    private var arrival: AnyTransition {
        reduceMotion ? PassportMotion.still : .asymmetric(
            insertion: .opacity.animation(Motion.reveal.delay(PassportMotion.partOut)).combined(with: .offset(y: -6)),
            removal: .opacity.animation(.easeOut(duration: PassportMotion.partOut))
        )
    }

    var body: some View {
        #if DEBUG
        let _ = SheetDragTrace.body("form")
        #endif
        VStack(spacing: Spacing.m) {
            switch stage {
            case .handle:
                profile.transition(arrival)
            case .name:
                nameOnly.transition(arrival)
            case .print:
                if place.isIntro {
                    // The intro's print is here, where the fields were; the sheet's is its card.
                    PassportSignUpCard(flow: flow, width: min(width, 320))
                        .padding(.vertical, Spacing.m)
                        .transition(arrival)
                }
            case .notifications:
                // Its banner and words are the step's picture and heading.
                PassportNotificationsButtons(flow: flow, place: place).transition(arrival)
            case .home:
                if case .intro(_, let finished) = place {
                    // A new phone still setting up says so here too (review N4): what is
                    // happening and what to do, never only Continue. Continue goes on; the
                    // Messages list and the Passport keep saying it until it is done.
                    if let setup = flow.setup {
                        PassportSetupStatus(setup: setup, problem: flow.service.setupProblem, centered: true)
                            .padding(.bottom, Spacing.s)
                            .transition(arrival)
                            .accessibilityIdentifier("introMessagesSetup")
                            .task(id: setup) { if setup == .keyMissing { flow.service.refreshJoinAvailability() } }
                        if setup == .keyMissing, flow.service.joinAvailability != .none {
                            // A scan can work (key-recovery-design §2): offered here too.
                            Button { showsJoinCode = true } label: {
                                Text(JoinWording.useAnotherDevice)
                                    .font(.body.weight(.semibold))
                                    .foregroundStyle(Style.accent)
                                    .frame(maxWidth: .infinity, minHeight: MessagesButtons.height)
                                    .contentShape(.rect)
                            }
                            .disabled(flow.isStartingFresh || flow.service.setupProblem != nil)
                            .accessibilityIdentifier("introMessagesUseAnotherDevice")
                            .transition(arrival)
                        }
                        if setup == .keyMissing {
                            // The same action as everywhere (docs/research/new-device-keys.md
                            // §3.2); Continue stays the step's main button.
                            Button { confirmsStartFresh = true } label: {
                                HStack(spacing: Spacing.s) {
                                    if flow.isStartingFresh { ProgressView().controlSize(.small) }
                                    Text(MessagesWording.startFresh)
                                }
                                .font(.body.weight(.semibold))
                                .foregroundStyle(Style.accent)
                                .frame(maxWidth: .infinity, minHeight: MessagesButtons.height)
                                .contentShape(.rect)
                            }
                            .disabled(flow.isStartingFresh || flow.service.setupProblem != nil)
                            .accessibilityIdentifier("introMessagesStartFresh")
                            .transition(arrival)
                            .accessibleQuestion(
                                MessagesWording.startFreshTitle(isPad: isPad), message: MessagesWording.startFreshWarning(isPad: isPad),
                                isPresented: $confirmsStartFresh, asAlert: $startFreshAsAlert
                            ) {
                                Button(MessagesWording.startFresh, role: .destructive) { Task { await flow.startFresh() } }
                            }
                            if flow.startFreshFailed {
                                Text(flow.startFreshNeedsPassport ? MessagesWording.startFreshLater : MessagesWording.startFreshFailed)
                                    .font(.footnote)
                                    .foregroundStyle(Style.inkSecondary)
                                    .multilineTextAlignment(.center)
                                    .accessibilityIdentifier("introMessagesStartFreshFailed")
                            }
                        } else if !setup.waits {
                            Button { flow.checkSetupAgain() } label: {
                                Text(MessagesWording.tryAgain)
                                    .font(.body.weight(.semibold))
                                    .foregroundStyle(Style.accent)
                                    .frame(maxWidth: .infinity, minHeight: MessagesButtons.height)
                                    .contentShape(.rect)
                            }
                            .disabled(flow.service.setupProblem != nil)
                            .accessibilityIdentifier("introMessagesSetupAgain")
                            .transition(arrival)
                        }
                    }
                    Button(action: finished) { PassportButtonLabel(title: String(localized: "Continue")) }
                        .passportMainButton()
                        .accessibilityIdentifier("introMessagesContinue")
                        // On the step's one button that always stays, so a change of the setup's
                        // state never tears them down mid-way.
                        .sheet(isPresented: $showsJoinCode) {
                            JoinCodeView(service: flow.service) { showsJoinCode = false }
                        }
                        .alert(
                            String(localized: "Enter the code we just emailed you"),
                            isPresented: Binding(get: { flow.introAsksCode }, set: { if !$0, flow.introAsksCode { flow.answerIntroCode(nil) } })
                        ) {
                            TextField("6-digit code", text: Binding(get: { flow.introCodeText }, set: { flow.introCodeText = $0 }))
                                .textContentType(.oneTimeCode)
                                .keyboardType(.numberPad)
                                .accessibilityIdentifier("introEmailCode")
                            Button("Continue") { flow.answerIntroCode(flow.introCodeText) }
                            Button("Cancel", role: .cancel) { flow.answerIntroCode(nil) }
                        } message: {
                            Text("To start fresh on this \(isPad ? "iPad" : "iPhone"), confirm it's you.")
                        }
                }
            case .stopped(let line):
                Text(line)
                    .font(.body)
                    .foregroundStyle(Style.ink)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier(place.lineID)
                if flow.isUpdateRequired {
                    // The way to the update, not only the line that asks for it (review §4).
                    Button { PassportUpdate.open() } label: { PassportButtonLabel(title: String(localized: "Update Plain")) }
                        .passportMainButton()
                        .accessibilityIdentifier("passportUpdate")
                }
            case .loading, .offer, .email:
                start.transition(arrival)
            }
            // Signed in and setting up: Continue is the way on; Not Now would mean nothing here.
            if case .intro(let notNow, _) = place, flow.stage != .print, flow.stage != .notifications,
               !(flow.stage == .home && flow.setup != nil) {
                Button(action: notNow) {
                    Text("Not Now")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(Style.ink.opacity(0.7))
                        .frame(maxWidth: .infinity, minHeight: MessagesButtons.height)
                        .contentShape(.rect)
                }
                .accessibilityIdentifier("introNotNow")
                .opacity(hidesNotNow ? 0 : 1)
                .disabled(hidesNotNow)
                .accessibilityHidden(hidesNotNow)
                .animation(Motion.quick, value: hidesNotNow)
            }
            Color.clear.frame(height: 0).id(PassportFormAnchor.end)
        }
        .coordinateSpace(.named(passportFormSpace))
        .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
            width = size.width
            let grew = abs(size.height - fit.height) > 1
            fit.height = size.height
            // A line, the suggestion or a button arriving under the open field (a failure, the
            // typo check, Resend, the spam line when the wait ends) is kept in view too.
            if grew, focus != nil { keepInView(focus, after: 0.1) }
        }
        .onChange(of: hidesNotNow) { _, hidden in notNowHidden?(hidden) }
        // Outside the measured height: the form's own size never counts it.
        .padding(.bottom, slack)
        .onChange(of: room, initial: true) { _, room in
            fit.room = room
            // The keyboard rising or settling changes the room: scroll again for the room it leaves.
            if focus != nil { keepInView(focus, after: 0.05) }
        }
        .animation(layout, value: phase)
        .animation(layout, value: flow.setup)
        .animation(layout, value: flow.stage == .print)
        .animation(layout, value: flow.stage == .notifications)
        .onChange(of: phase, initial: true) { _, phase in focusFor(phase) }
        .onChange(of: focus) { _, field in fieldFocused(field) }
        .onChange(of: flow.emailStep) { _, step in
            if step == .code, let sentTo = flow.sentTo {
                UIAccessibility.post(notification: .announcement, argument: String(localized: "Code sent to \(sentTo)"))
            }
        }
        .onChange(of: flow.failure) { _, failure in
            // Every failure is spoken: a VoiceOver user hears what happened and what to do.
            if let line = failure?.line { UIAccessibility.post(notification: .announcement, argument: line) }
        }
        // "Sign in again" reached another account (review M10): nothing is erased unless asked.
        // An alert, centered: the sign-in raised it, not a control (a dialog on the whole form
        // pointed at the screen's top on a wide screen).
        .alert(
            LocalizedStringKey("This is a different account"),
            isPresented: Binding(get: { flow.asksAccountSwitch }, set: { if !$0 { Task { await flow.cancelAccountSwitch() } } })
        ) {
            Button("Use This Account", role: .destructive) {
                let delivery = flow.prepareSignInDelivery()
                Task { await flow.confirmAccountSwitch(preparedDelivery: delivery) }
            }
            Button("Cancel", role: .cancel) { Task { await flow.cancelAccountSwitch() } }
        } message: {
            Text("Messages on this device from your other account will be deleted.")
        }
        .onChange(of: flow.busy) { _, busy in
            if busy == .code { UIAccessibility.post(notification: .announcement, argument: String(localized: "Checking code")) }
            if busy == .email { UIAccessibility.post(notification: .announcement, argument: String(localized: "Sending code")) }
        }
    }

    // MARK: Start, email and code

    /// Apple's button, the email button that opens into the field, the code under it, and one
    /// line under the part that is open.
    private var start: some View {
        VStack(spacing: Spacing.m) {
            // Apple's own button, the main action; it signs in and signs up alike. It stays while
            // the email opens, so changing one's mind is one tap (HIG: never less prominent).
            AppleContinueButton(busy: flow.busy == .apple, identifier: place.appleID) {
                triggerAppleContinue()
            }
            .frame(maxWidth: .infinity, minHeight: MessagesButtons.height, maxHeight: MessagesButtons.height)
            .opacity(hidesApple ? 0 : 1)
            .allowsHitTesting(!hidesApple)
            .accessibilityHidden(hidesApple)
            .animation(Motion.quick, value: hidesApple)
            VStack(spacing: Spacing.s) {
                emailField
                if phase == .email, let suggestion = flow.emailSuggestion {
                    Button { flow.takeEmailSuggestion() } label: {
                        Text("Did you mean **\(suggestion)**?")
                            .font(.subheadline)
                            .multilineTextAlignment(.center)
                    }
                    .foregroundStyle(Style.accent)
                    .frame(minHeight: Metrics.tapTarget)
                    .disabled(flow.busy != nil)
                    .accessibilityIdentifier("passportEmailSuggestion")
                    .transition(arrival)
                }
                if phase == .code {
                    code.transition(arrival)
                }
                // A failure with no words of its own (another account, asked about above) is no problem line.
                PassportLine(text: line, isProblem: flow.failure?.line != nil)
                    .accessibilityIdentifier(lineID)
                    .id(PassportFormAnchor.email).formBottom(of: .email, in: fit)
                if flow.failure == .noAccount {
                    // "Sign in again" with a method no account uses: the way to a new account,
                    // after one confirmation (review M10).
                    Button("Use a New Account") { confirmsNewAccount = true }
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Style.accent)
                        .frame(minHeight: Metrics.tapTarget)
                        .accessibilityIdentifier("passportNewAccount")
                        .transition(fade)
                        .confirmationDialog("Start a new account?", isPresented: $confirmsNewAccount, titleVisibility: .visible) {
                            Button("Use a New Account", role: .destructive) { Task { await flow.startNewAccount() } }
                            Button("Cancel", role: .cancel) {}
                        } message: {
                            Text("Messages on this device from your old account will be deleted.")
                        }
                }
                if phase == .code, flow.canSubmitCode, let failure = flow.failure, ![.codeWrong, .codeExpired, .differentAccount, .noAccount].contains(failure) {
                    // The code was not checked (offline, the server): the same digits again.
                    Button("Try Again") {
                        let delivery = flow.canSubmitCode && flow.sentTo != nil ? flow.prepareSignInDelivery() : nil
                        Task { await flow.submitCode(preparedDelivery: delivery) }
                    }
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Style.accent)
                        .frame(minHeight: Metrics.tapTarget)
                        .accessibilityIdentifier("passportCodeRetry")
                        .transition(fade)
                }
                if phase == .code {
                    // The anchor's room under it keeps the last control clear of the keyboard.
                    CodeHelp(flow: flow).padding(.bottom, Spacing.s).id(PassportFormAnchor.code).formBottom(of: .code, in: fit).transition(arrival)
                }
            }
            developmentButtons
            PassportTermsLine(environment: flow.environment)
                .accessibilityIdentifier("passportTerms")
        }
    }

    private var lineID: String {
        switch phase {
        case .email: "passportEmailLine"
        case .code: "passportCodeLine"
        default: place.lineID
        }
    }

    /// The line under the open part: what went wrong, or what happens next.
    private var line: String? {
        if let line = flow.failure?.line { return line }
        switch phase {
        case .email: return flow.endLine ?? String(localized: "We'll email you a 6-digit code.")
        case .code: return flow.codeResent ? String(localized: "New code sent. Use the newest email.") : String(localized: "Enter the code we emailed you.")
        default:
            // The heading over the form says what Messages is, on the sheet and the intro alike:
            // the line speaks only after a session ended.
            return flow.offerNote
        }
    }

    /// Continue with Email, which opens into the email field where it stands: one shape that
    /// grows from the button's capsule into the field's rounded card, the label giving way to the
    /// field. With the code out, the address stays here, and a tap on it changes it.
    private var emailField: some View {
        let open = phase == .email || phase == .code
        let shape = RoundedRectangle(cornerRadius: open ? 14 : MessagesButtons.height / 2, style: .continuous)
        let ring: Color = if !open {
            Style.ink.opacity(0.18)
        } else if flow.failure == .emailInvalid {
            Style.destructive
        } else {
            Style.hairline
        }
        return ZStack {
            if phase == .code {
                sentTo
                    .padding(.leading, Spacing.l)
                    .padding(.trailing, Spacing.s)
                    .transition(fade)
            } else if open {
                HStack(spacing: Spacing.s) {
                    TextField("Email", text: Binding(get: { flow.emailText }, set: { flow.setEmailText($0) }))
                        .textContentType(.emailAddress)
                        .keyboardType(.emailAddress)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        // Return sends the code; an address that can't be one says so in the line.
                        .submitLabel(.continue)
                        .font(.body)
                        .foregroundStyle(Style.ink)
                        .focused($focus, equals: .email)
                        .onSubmit {
                            // The keyboard stays: the code takes it next, or the address is fixed here.
                            focus = .email
                            Task { await flow.sendCode() }
                        }
                        .accessibilityIdentifier("passportEmailField")
                    emailTrailing
                }
                .padding(.leading, Spacing.l)
                .padding(.trailing, Spacing.s)
                .transition(fade)
            } else {
                Button {
                    if place.isIntro { Signposts.signposter.emitEvent(Signposts.introMessagesAction, "email") }
                    Signposts.signposter.emitEvent(Signposts.passportReveal, "email")
                    flow.startEmail()
                } label: {
                    // Its words grow and wrap, never cut ("Continue with…" at the accessibility
                    // sizes): only fixed-height chrome stops growing (docs/ui-reference.md).
                    Label("Continue with Email", systemImage: "envelope")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(Style.accent)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: typeSize.isAccessibilitySize)
                        .padding(.vertical, typeSize.isAccessibilitySize ? Spacing.s : 0)
                        .frame(maxWidth: .infinity, maxHeight: typeSize.isAccessibilitySize ? nil : .infinity)
                        .contentShape(.rect)
                }
                .accessibilityIdentifier(place.emailID)
                .transition(fade)
            }
        }
        // Closed, exactly the height of Apple's button: its label fills the capsule for the tap,
        // and must not stretch it into the room the page leaves (it did, to 250 pt, on the sheet
        // and the intro: captures 2026-12-05).
        // At the accessibility sizes it grows with its words instead.
        .frame(minHeight: open ? 56 : MessagesButtons.height, maxHeight: open || typeSize.isAccessibilitySize ? nil : MessagesButtons.height)
        .formTop(of: .email, in: fit)
        .background { if open { shape.fill(Style.card) } }
        .overlay { shape.strokeBorder(ring, lineWidth: open && flow.failure == .emailInvalid ? 1.5 : 1) }
        .disabled(flow.busy != nil && flow.busy != .email)
    }

    /// With the code out, the address it went to, whole: it wraps rather than cut off (it read
    /// "ana@exa…" at the accessibility sizes, final batch 2026-12-06), with Change beside it, or
    /// under it where the two don't fit on one line. A tap on the address changes it too.
    private var sentTo: some View {
        let address = Button { changeEmail() } label: {
            Text(flow.sentTo ?? flow.emailText)
                .font(.body)
                .foregroundStyle(Style.inkSecondary)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, minHeight: Metrics.tapTarget, alignment: .leading)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Email")
        .accessibilityValue(flow.sentTo ?? flow.emailText)
        .accessibilityHint("Changes the address")
        .accessibilityIdentifier("passportSentTo")
        let change = Button("Change") { changeEmail() }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(Style.accent)
            .frame(minWidth: Metrics.tapTarget, minHeight: Metrics.tapTarget)
            .accessibilityIdentifier("passportChangeEmail")
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: Spacing.s) {
                address.fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 0)
                change
            }
            VStack(alignment: .leading, spacing: 0) {
                address
                change
            }
            .padding(.vertical, Spacing.xs)
        }
    }

    /// At the field's end: the arrow that sends the code, or a spinner while it goes.
    @ViewBuilder private var emailTrailing: some View {
        if flow.busy == .email {
            ProgressView()
                .controlSize(.regular)
                .frame(width: Metrics.tapTarget, height: Metrics.tapTarget)
                .accessibilityLabel("Sending code")
                .transition(fade)
        } else {
            Button { Task { await flow.sendCode() } } label: {
                // `submit`: the arrow that turns around in right-to-left languages.
                Image(glyph: .submit)
                    .font(.system(size: 30))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(flow.canSendCode ? Style.accent : Style.inkSecondary.opacity(0.5))
                    .frame(width: Metrics.tapTarget, height: Metrics.tapTarget)
                    .contentShape(.rect)
            }
            .disabled(!flow.canSendCode)
            .accessibilityLabel("Send Code")
            .accessibilityIdentifier("passportSendCode")
            .transition(fade)
        }
    }

    private func changeEmail() {
        Signposts.signposter.emitEvent(Signposts.passportReveal, "change")
        flow.changeEmail()
    }

    /// The code: six digits, the number pad, and the code from Mail above the keyboard. The
    /// sixth digit sends it.
    private var code: some View {
        HStack {
            TextField("Code", text: Binding(get: { flow.codeText }, set: { flow.setCodeText($0) }), prompt: Text("6-digit code").font(.title3))
                .textContentType(.oneTimeCode)
                .keyboardType(.numberPad)
                .font(.system(.title2, design: .monospaced).weight(.semibold))
                .multilineTextAlignment(.center)
                .focused($focus, equals: .code)
                .accessibilityLabel("Code, 6 digits")
                .accessibilityIdentifier("passportCodeField")
            if flow.busy == .code { ProgressView().controlSize(.small).accessibilityLabel("Checking code") }
        }
        .passportField(ring: flow.failure == .codeWrong || flow.failure == .codeExpired ? .problem : .rest)
        .formTop(of: .code, in: fit)
    }

    @ViewBuilder private var developmentButtons: some View {
        if flow.canUseDevelopmentSignIn {
            switch phase {
            case .start:
                Button("Test Sign-In") {
                    let delivery = flow.canUseDevelopmentSignIn ? flow.prepareSignInDelivery() : nil
                    Task { await flow.signInForDevelopment(preparedDelivery: delivery) }
                }
                    .font(.footnote)
                    .foregroundStyle(Style.inkSecondary)
                    .frame(minHeight: Metrics.tapTarget)
                    .accessibilityIdentifier("passportTestSignIn")
            case .code:
                Button("Fill Test Code") { Task { await flow.fillDevelopmentCode() } }
                    .font(.footnote)
                    .foregroundStyle(Style.inkSecondary)
                    .frame(minHeight: Metrics.tapTarget)
                    .accessibilityIdentifier("passportFillTestCode")
            default:
                EmptyView()
            }
        }
    }

    // MARK: Profile

    /// The name (prefilled from Apple when it sent one, focused when empty) and the username
    /// (suggested from the name, checked as it is typed), then Continue.
    private var profile: some View {
        VStack(spacing: Spacing.m) {
            TextField("Name (optional)", text: Binding(get: { flow.nameText }, set: { flow.setNameText($0) }))
                .textContentType(.name)
                .textInputAutocapitalization(.words)
                .submitLabel(.next)
                .font(.body)
                .focused($focus, equals: .name)
                .onSubmit { focus = .handle }
                .accessibilityLabel("Name, optional")
                .accessibilityIdentifier("passportNameField")
                .passportField(ring: .rest)
                .formTop(of: .name, in: fit)
            HStack(spacing: 2) {
                Text("@").foregroundStyle(Style.inkSecondary).accessibilityHidden(true)
                TextField("username", text: Binding(get: { flow.handleText }, set: { flow.setHandleText($0) }))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.asciiCapable)
                    // No `.username` content type: it raises the Passwords bar, which has nothing
                    // for a username that does not exist yet.
                    .submitLabel(.continue)
                    .focused($focus, equals: .handle)
                    // Return is Continue: at once when the name is free, after the check while it
                    // runs; otherwise the line under the field says why.
                    .onSubmit {
                        focus = .handle
                        triggerHandleSubmit()
                    }
                    .accessibilityLabel("Username")
                    .accessibilityIdentifier("passportHandleField")
                HandleMark(status: flow.handleStatus)
            }
            .font(.system(.title3, design: .serif).weight(.semibold))
            .passportField(ring: handleRing)
            .formTop(of: .handle, in: fit)
            .id(PassportFormAnchor.handle).formBottom(of: .handle, in: fit)
            PassportLine(
                text: flow.handleStatus.line ?? flow.failure?.line
                    ?? (flow.handleText.isEmpty ? String(localized: "Choose a username so friends can find you.") : String(localized: "People you message see your name and username.")),
                isProblem: flow.handleStatus.isUnavailable || flow.failure != nil
            )
            .accessibilityIdentifier("passportHandleLine")
            .id(PassportFormAnchor.handleLine).formBottom(of: .handleLine, in: fit)
            if case .failed = flow.handleStatus {
                Button("Try Again") { flow.retryHandleCheck() }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Style.accent)
                    .frame(minHeight: Metrics.tapTarget)
                    .accessibilityIdentifier("passportHandleRetry")
            }
            Button { triggerHandleContinue() } label: {
                PassportButtonLabel(title: String(localized: "Continue"), isBusy: flow.busy == .handle)
            }
            .passportMainButton()
            .disabled(!flow.canSetHandle)
            .accessibilityLabel(flow.busy == .handle ? "Saving" : "Continue")
            .accessibilityIdentifier("passportHandleContinue")
            .padding(.bottom, Spacing.s)
        }
    }

    /// A returning account whose name did not come back (protocol §9A): the name alone, once.
    private var nameOnly: some View {
        VStack(spacing: Spacing.m) {
            TextField("Name (optional)", text: Binding(get: { flow.nameText }, set: { flow.setNameText($0) }))
                .textContentType(.name)
                .textInputAutocapitalization(.words)
                .submitLabel(.continue)
                .font(.body)
                .focused($focus, equals: .name)
                .onSubmit {
                    focus = .name
                    let delivery = flow.prepareSaveNameDelivery()
                    Task { await flow.saveName(preparedDelivery: delivery) }
                }
                .accessibilityLabel("Name, optional")
                .accessibilityIdentifier("passportNameField")
                .passportField(ring: .rest)
                .formTop(of: .name, in: fit)
                .id(PassportFormAnchor.handle).formBottom(of: .handle, in: fit)
            PassportLine(text: flow.failure?.line ?? String(localized: "People you message see your name."), isProblem: flow.failure != nil)
                .accessibilityIdentifier("passportNameLine")
                .id(PassportFormAnchor.nameLine).formBottom(of: .nameLine, in: fit)
            Button {
                let delivery = flow.prepareSaveNameDelivery()
                Task { await flow.saveName(preparedDelivery: delivery) }
            } label: {
                PassportButtonLabel(title: String(localized: "Continue"), isBusy: flow.busy == .name)
            }
            .passportMainButton()
            .disabled(!flow.canSaveName)
            .accessibilityLabel(flow.busy == .name ? "Saving" : "Continue")
            .accessibilityIdentifier("passportNameContinue")
            .padding(.bottom, Spacing.s)
        }
    }

    private var handleRing: PassportFieldRing {
        if flow.handleStatus.isUnavailable { return .problem }
        return flow.handleStatus == .available ? .good : .rest
    }

    // MARK: Actions

    func triggerAppleContinue() {
        if place.isIntro { Signposts.signposter.emitEvent(Signposts.introMessagesAction, "apple") }
        let delivery = flow.prepareSignInDelivery()
        Task { await flow.continueWithApple(preparedDelivery: delivery) }
    }

    func triggerHandleSubmit() {
        let delivery = flow.prepareSubmitHandleDelivery()
        Task { await flow.submitHandle(preparedDelivery: delivery) }
    }

    func triggerHandleContinue() {
        let delivery = flow.prepareSetHandleDelivery()
        Task { await flow.setHandle(preparedDelivery: delivery) }
    }

    // MARK: Focus

    /// Each part that opens takes the keyboard: the email, the code, the empty name (else the
    /// username). The field is in the hierarchy a moment after its phase, so focus follows then.
    private func focusFor(_ phase: PassportFlow.FormPhase) {
        let field: PassportFormField? = switch phase {
        case .email: .email
        case .code: .code
        case .profile: flow.nameText.isEmpty || flow.stage == .name ? .name : .handle
        case .start, .other: nil
        }
        if phase == .code {
            Signposts.signposter.emitEvent(Signposts.passportReveal, "code")
        } else if phase == .profile {
            Signposts.signposter.emitEvent(Signposts.passportReveal, "profile")
        }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(60))
            guard flow.formPhase == phase else { return }
            focus = field
        }
    }

    /// Any field that takes the keyboard is scrolled clear of it, with what follows it.
    private func fieldFocused(_ field: PassportFormField?) {
        // After the keyboard's own rise, so the room it leaves is known.
        keepInView(field, after: FixedChoices.passportKeyboardSettle)
    }

    /// Keeps the open field in view: the whole form when it fits over the keyboard (the intro's Not
    /// Now with it), else the field with its line and the controls under it.
    private func keepInView(_ field: PassportFormField?, after delay: TimeInterval) {
        #if DEBUG
        SheetDragTrace.body("keep")
        #endif
        fit.pending?.cancel()
        guard let field, let scroll else {
            if slack != 0 { withAnimation(reveal) { slack = 0 } }
            hidesNotNow = false
            hidesApple = false
            return
        }
        let own: PassportFormAnchor = switch field {
        case .email: .email
        case .code: .code
        // Where the whole form doesn't fit (a phone on its side, an accessibility size), the field
        // and its line come first; Continue is a scroll away, and Return is Continue. The name
        // keeps the username under it in view.
        case .name: flow.stage == .name ? .nameLine : .handle
        case .handle: .handleLine
        }
        fit.pending = Task { @MainActor in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            // The whole form, or where it doesn't fit, the open field and all under it (the
            // intro's Not Now whole, never cut by the keyboard's edge), else the field, its line
            // and the controls under it.
            // What follows the field's controls can't all be whole: Not Now steps out of sight.
            hidesNotNow = !fit.fits && !fit.tailFits(from: field)
            hidesApple = !fit.fits && (field == .email || field == .code)
            if !fit.fits, fit.tailFits(from: field) || fit.controlsFit(from: field, to: own) {
                // The field at the top of the room, everything under it whole (or at least its
                // line and controls), and what is over it wholly out of view: never half under the
                // header or the dawn window.
                // The form makes room under itself for that scroll, so the controls over the
                // field go wholly out of view (design round, 2026-12-06): a whole room's worth,
                // not the measured remainder, since the field's measured top can lag a part
                // still arriving (the code's), and a slack cut short stopped the scroll before
                // the field reached the top (the Duo's inner sheet, ui-polish-2).
                slack = fit.room
                // The code keeps the address it went to (and Change) over it when they and all
                // under them fit: the address is the email field's place in that step.
                let top: PassportFormField = field == .code && fit.tailFits(from: .email) ? .email : field
                try? await Task.sleep(for: .milliseconds(30))
                guard !Task.isCancelled else { return }
                // A small gap under the header or the dawn window, never the field's border against
                // it (design round, 2026-12-06): the spacing over a field is at least as much, so
                // what is over it stays wholly out of view.
                let inset = UnitPoint(x: 0.5, y: Spacing.s / max(fit.room, 1))
                withAnimation(reveal) { scroll.scrollTo(FieldTop(field: top), anchor: inset) }
                return
            }
            slack = 0
            let anchor = fit.fits ? PassportFormAnchor.end : own
            withAnimation(reveal) { scroll.scrollTo(anchor, anchor: .bottom) }
        }
    }
}

/// Under the code: Open Mail and Resend Code side by side (stacked when they don't fit), and
/// after the resend wait, where to look for a code that did not come.
private struct CodeHelp: View {
    var flow: PassportFlow

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let left = max(0, Int(ceil((flow.resendAt ?? .distantPast).timeIntervalSince(context.date))))
            VStack(spacing: 0) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: Spacing.xl) {
                        OpenMailButton()
                        resend(left)
                    }
                    VStack(spacing: 0) {
                        OpenMailButton()
                        resend(left)
                    }
                }
                if left == 0, flow.failure == nil, !flow.codeResent {
                    Text("No email? Check your spam folder.")
                        .font(.footnote)
                        .foregroundStyle(Style.inkSecondary)
                        .multilineTextAlignment(.center)
                        .transition(.opacity)
                        .accessibilityIdentifier("passportCodeSpam")
                }
            }
            .animation(Motion.quick, value: left == 0)
        }
    }

    private func resend(_ left: Int) -> some View {
        Button {
            Task { await flow.resendCode() }
        } label: {
            Text(left > 0 ? String(localized: "Resend in \(Duration.seconds(left).formatted(.time(pattern: .minuteSecond)))") : String(localized: "Resend Code"))
                .monospacedDigit()
                .contentTransition(.numericText(countsDown: true))
        }
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(left > 0 ? Style.inkSecondary : Style.accent)
        .frame(minHeight: Metrics.tapTarget)
        .disabled(left > 0 || flow.busy != nil)
        .accessibilityLabel(left > 0 ? "Resend Code in \(left) seconds" : "Resend Code")
        .accessibilityIdentifier("passportResendCode")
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
                    Label(apps.count == 1 ? "Open \(apps[0].name)" : "Open Email App", systemImage: "envelope.open")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Style.accent)
                        .frame(minHeight: Metrics.tapTarget)
                        .contentShape(.rect)
                }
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
                UIAccessibility.post(notification: .announcement, argument: String(localized: "Couldn't open \(app.name). Open your email app to get the code."))
            }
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
/// Update Plain: Plain's App Store page, for every install (`FixedChoices.passportUpdateURLs`:
/// App Review's install can't be told from TestFlight's, and the page is right for review and
/// the App Store).
@MainActor
enum PassportUpdate {
    static func open() {
        Signposts.signposter.emitEvent(Signposts.passportUpdate)
        let urls = FixedChoices.passportUpdateURLs
        UIApplication.shared.open(urls.first) { opened in
            if !opened { UIApplication.shared.open(urls.fallback) }
        }
    }
}
#endif
