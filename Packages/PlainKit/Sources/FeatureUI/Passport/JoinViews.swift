import Messages

// Use Another Device (docs/research/key-recovery-design.md §0.1, §4.2): the new device's code and
// the old device's question, in the tightened words.

/// Every string of Use Another Device (key-recovery-design §0.1): one short title and at most
/// one short line per screen.
nonisolated enum JoinWording {
    static let useAnotherDevice = String(localized: "Use Another Device")
    static let scanThisCode = String(localized: "Scan This Code")
    static let codeLine = String(localized: "On your other device, open Messages and tap Scan Code.")
    static let codeLineUpdate = String(localized: "Update Plain on your other device, then tap Scan Code there.")
    static let codeFailed = String(localized: "That didn't work. Scan again.")
    static let tooManyCodes = String(localized: "Too many codes. Try again later.")
    static let offline = String(localized: "You're offline.")
    static let unreachable = String(localized: "Can't reach Plain.")
    /// The code's line while it waits: what happened, then the way on (it resumes by itself).
    static let codeOffline = String(localized: "You're offline. Connect to get a code.")
    static let codeUnreachable = String(localized: "Can't reach Plain. Trying again.")
    static let bringing = String(localized: "Bringing your messages")
    /// VoiceOver's name for the spinner while a scanned code is checked.
    static let checkingCode = String(localized: "Checking code")
    static let cancel = String(localized: "Cancel")
    static let codeSpoken = String(localized: "Code for your other device.")

    /// Why setup is not moving; it resumes by itself.
    static func setupProblem(_ problem: SetupProblem) -> String {
        switch problem {
        case .offline: offline
        case .unreachable: unreachable
        }
    }

    static func scanRow(isPad: Bool) -> String {
        isPad ? String(localized: "Scan Code for New iPad") : String(localized: "Scan Code for New iPhone")
    }

    static func allowTitle(isPad: Bool) -> String {
        isPad ? String(localized: "Let another iPad in?") : String(localized: "Let another iPhone in?")
    }

    static let allowLine = String(localized: "Allow only if you're holding it.")
    static let allow = String(localized: "Allow")
    /// Face ID's (or the passcode's) reason, shown by the system.
    static let allowReason = String(localized: "Let another device into your messages.")

    static func sending(isPad: Bool) -> String {
        isPad ? String(localized: "Sending to your iPad") : String(localized: "Sending to your iPhone")
    }

    static func done(isPad: Bool) -> String {
        isPad ? String(localized: "Your iPad is set up.") : String(localized: "Your iPhone is set up.")
    }

    static func notFinished(isPad: Bool) -> String {
        isPad ? String(localized: "Your iPad couldn't finish.") : String(localized: "Your iPhone couldn't finish.")
    }

    /// Where its next code is: the new device shows it.
    /// The wait ran out with no word: the new device may still be setting up.
    static func unconfirmed(isPad: Bool) -> String {
        isPad ? String(localized: "Your iPad may still be setting up.") : String(localized: "Your iPhone may still be setting up.")
    }

    static func unconfirmedLine(isPad: Bool) -> String {
        isPad ? String(localized: "Check Messages on your iPad.") : String(localized: "Check Messages on your iPhone.")
    }

    /// The scanned code could not be checked (nothing was sent yet).
    static let checkFailed = String(localized: "Couldn't check this code.")

    static func notFinishedLine(isPad: Bool) -> String {
        isPad ? String(localized: "Scan the new code on your iPad.") : String(localized: "Scan the new code on your iPhone.")
    }

    /// The new device closed its code: it has none until the person asks it for one.
    static func stopped(isPad: Bool) -> String {
        isPad ? String(localized: "Your iPad closed its code.") : String(localized: "Your iPhone closed its code.")
    }

    static func stoppedLine(isPad: Bool) -> String {
        isPad ? String(localized: "On your iPad, tap Use Another Device, then scan.")
            : String(localized: "On your iPhone, tap Use Another Device, then scan.")
    }

    static let ok = String(localized: "OK")
    static let scanAgain = String(localized: "Scan Again")
    static let tryAgain = String(localized: "Try Again")
    static let close = String(localized: "Done")

    static func refusal(_ refusal: JoinRefusal) -> String {
        switch refusal {
        case .otherAccount: String(localized: "This code is for another account.")
        case .expired: String(localized: "This code has expired.")
        case .used: String(localized: "This code was already used.")
        case .tooManyDevices: String(localized: "Messages is on too many devices.")
        case .notSetUp: String(localized: "Finish setting up Messages here first.")
        case .signedOut: String(localized: "Sign in to Messages first.")
        case .offline: String(localized: "You're offline.")
        case .failed: String(localized: "Couldn't send.")
        }
    }

    /// The way on, under a refusal's title, where the title does not already say it (the button
    /// under it does the rest: Scan Again, Try Again or OK).
    static func refusalLine(_ refusal: JoinRefusal) -> String? {
        switch refusal {
        case .expired, .used: String(localized: "The new code is on your other device.")
        case .otherAccount: String(localized: "Use the same account on both devices.")
        case .tooManyDevices: String(localized: "Sign out on one you don't use.")
        case .notSetUp, .signedOut, .offline, .failed: nil
        }
    }
}

#if os(iOS)
import BrowserCore
import DesignSystem
import LocalAuthentication
import PerfSignposts
import SwiftUI
import UIKit

/// How the join sheets change state. Under Reduce Motion nothing moves or resizes (ui-motion
/// §4.4): the layout takes its end at once, and only opacity crossfades.
enum JoinMotion {
    /// The animation for a change that moves or resizes the layout.
    static func layout(reduceMotion: Bool) -> Animation? { reduceMotion ? nil : Motion.content }
    /// The animation for a part whose frame never changes with the state (the code's square).
    static func fade(reduceMotion: Bool) -> Animation? { reduceMotion ? Motion.crossfadeAnimation : nil }
}

/// The new device's code (§4.2): Cancel, the title, the code, one line. The code is live while
/// the screen shows; it changes by a crossfade only. Leaving the screen ends it; so does the
/// sign-in ending or Messages becoming ready.
struct JoinCodeView: View {
    let service: any PassportService
    let onDone: () -> Void
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    /// The last rendered code and the generation it belongs to: a new code shows only once its
    /// picture is ready, then crossfades in.
    @State private var rendered: (generation: Int, image: UIImage)?
    @State private var closed = false

    private var isPad: Bool { UIDevice.current.userInterfaceIdiom == .pad }
    private var isBringing: Bool { service.joinCode == .bringing }

    var body: some View {
        NavigationStack {
            GeometryReader { proxy in
                let side = max(0, min(proxy.size.width - 2 * Spacing.l, proxy.size.height * 0.5, 320))
                ScrollView {
                    VStack(spacing: Spacing.l) {
                        Text(isBringing ? JoinWording.bringing : JoinWording.scanThisCode)
                            .font(.title2.weight(.semibold))
                            .foregroundStyle(Style.ink)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                            .contentTransition(.opacity)
                            .accessibilityAddTraits(.isHeader)
                            .accessibilityIdentifier("joinCodeTitle")
                        codeArea(side: max(side, 160))
                            // Its size never changes with the state: under Reduce Motion only
                            // the code and the marks in it crossfade.
                            .animation(JoinMotion.fade(reduceMotion: reduceMotion), value: phaseKey)
                        if let line {
                            Text(line)
                                .font(.body)
                                .foregroundStyle(Style.inkSecondary)
                                .multilineTextAlignment(.center)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: 360)
                                .contentTransition(.opacity)
                                .transition(reduceMotion ? .opacity.animation(Motion.crossfadeAnimation) : .opacity)
                                .accessibilityIdentifier("joinCodeLine")
                        }
                    }
                    .padding(.horizontal, Spacing.l)
                    .padding(.vertical, Spacing.xl)
                    .frame(maxWidth: .infinity, minHeight: proxy.size.height)
                    // Under Reduce Motion nothing moves or resizes (ui-motion §4.4): places and
                    // sizes take their end at once; only opacity crossfades.
                    .animation(JoinMotion.layout(reduceMotion: reduceMotion), value: phaseKey)
                }
                .scrollBounceBehavior(.basedOnSize)
            }
            .paperSheet()
            .sheetTitle("", leading: {
                // Once the key is here, setting up finishes by itself: nothing to cancel.
                if !isBringing {
                    Button(JoinWording.cancel) { close() }
                        .accessibilityIdentifier("joinCodeCancel")
                }
            }, trailing: { EmptyView() })
        }
        .interactiveDismissDisabled(isBringing)
        .onAppear {
            Signposts.signposter.emitEvent(Signposts.joinOpen)
            service.startJoinCode(isPad: isPad)
            UIApplication.shared.isIdleTimerDisabled = true
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            service.stopJoinCode()
        }
        .onChange(of: scenePhase) { _, phase in
            // Leaving Plain ends the code; a return shows the card again.
            if phase == .background { close() }
        }
        // Ready, signed out, the sign-in ended or banned: the code has nothing left to do.
        .onChange(of: isSettingUp, initial: true) { _, settingUp in if !settingUp { close() } }
        // The key came but setting up did not finish (the network): back to the card, which
        // goes on by itself; the code it showed is spent.
        .onChange(of: service.joinCode) { old, new in if old == .bringing, new == .idle { close() } }
    }

    private var isSettingUp: Bool { if case .settingUp = service.account { true } else { false } }

    private func close() {
        guard !closed else { return }
        closed = true
        UIApplication.shared.isIdleTimerDisabled = false
        onDone()
    }

    /// Which content shows, for the crossfade: the code, its replacement, or a state.
    private var phaseKey: String {
        switch service.joinCode {
        case .code: "code\(rendered?.generation ?? 0)"
        case .bringing: "bringing"
        case .offline, .unreachable, .tooManyCodes: "wait\(rendered?.generation ?? 0)"
        default: "start"
        }
    }

    private var line: String? {
        switch service.joinCode {
        case .offline: JoinWording.codeOffline
        case .unreachable: JoinWording.codeUnreachable
        case .tooManyCodes: JoinWording.tooManyCodes
        case .code(_, _, true): JoinWording.codeFailed
        case .bringing: nil
        default: service.joinAvailability == .update ? JoinWording.codeLineUpdate : JoinWording.codeLine
        }
    }

    private var isDimmed: Bool {
        switch service.joinCode {
        case .offline, .unreachable, .tooManyCodes: true
        default: false
        }
    }

    @ViewBuilder private func codeArea(side: CGFloat) -> some View {
        ZStack {
            // The light plate a scanner reads the code on: only under a code. A wait or the
            // spinner sits on the screen itself (in dark mode an empty plate is a blank box).
            if rendered != nil, !isBringing {
                RoundedRectangle(cornerRadius: PassportCardMetrics.radius, style: .continuous)
                    .fill(Color(uiColor: BrandArt.paperField))
                    .environment(\.colorScheme, .light)
                    .transition(.opacity)
            }
            if isBringing {
                ProgressView()
                    .transition(.opacity)
                    .accessibilityLabel(JoinWording.bringing)
                    .accessibilityIdentifier("joinBringing")
            } else if let rendered {
                Image(uiImage: rendered.image)
                    .resizable()
                    .interpolation(.none)
                    .scaledToFit()
                    .padding(Spacing.s)
                    // While it waits (offline, a limit) the last code stays, quiet.
                    .opacity(isDimmed ? 0.3 : 1)
                    .id(rendered.generation)
                    .transition(.opacity)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(JoinWording.codeSpoken)
                    .accessibilityIdentifier("joinCode")
                    .environment(\.colorScheme, .light)
            } else if isDimmed {
                // A wait with no code yet: a still mark, never a spinner that suggests work.
                Image(systemName: service.joinCode == .offline ? Glyph.offline.rawValue : Glyph.waiting.rawValue)
                    .font(.largeTitle)
                    .foregroundStyle(Style.inkSecondary)
                    .transition(.opacity)
                    .accessibilityHidden(true)
            } else {
                ProgressView().transition(.opacity)
            }
        }
        .frame(width: side, height: side)
        .task(id: renderKey(side: side)) {
            guard case .code(let text, let generation, _) = service.joinCode, rendered?.generation != generation || renderedSide != side
            else { return }
            await render(text, generation: generation, side: side)
        }
    }

    @State private var renderedSide: CGFloat = 0

    private func renderKey(side: CGFloat) -> String {
        if case .code(_, let generation, _) = service.joinCode { return "\(generation)-\(Int(side))" }
        return "none-\(Int(side))"
    }

    private func render(_ text: String, generation: Int, side: CGFloat) async {
        let pixels = Int(((side - 2 * Spacing.s) * displayScale).rounded(.down))
        guard pixels > 0 else { return }
        let scale = displayScale
        // Off the main thread (the main thread is for UI only).
        let result = await Task.detached(priority: .userInitiated) { PassportQR.render(text, sidePixels: pixels) }.value
        guard !Task.isCancelled, let result else { return }
        rendered = (generation, UIImage(cgImage: result.image, scale: scale, orientation: .up))
        renderedSide = side
    }
}

/// The question a scan opens, as the Passport presents it.
struct JoinAllowSheet: Identifiable {
    let id = UUID()
    let phase: JoinAllowView.Phase
}

/// The old device's question after a scan (§4.2), and what follows Allow: sending, then done or
/// not finished. A failure says what happened and offers the one way on (`NextStep`): Scan Again,
/// Try Again, or OK where the way on is somewhere else; Done closes it.
struct JoinAllowView: View {
    enum Phase: Equatable {
        /// The scanned code is being checked with the server.
        case checking(String)
        case ask(JoinRequest)
        case sending(JoinRequest)
        case done(isPad: Bool)
        case notFinished(isPad: Bool)
        /// The new device closed its code before the key reached it (`JoinOutcome.stopped`).
        case stopped(isPad: Bool)
        /// No word from the new device before the wait ran out (`JoinOutcome.unconfirmed`).
        case unconfirmed(isPad: Bool)
        /// `retry`: the step Try Again repeats (the check of the code, or the question again,
        /// which confirms the owner again), when the failure was the network's.
        case refused(JoinRefusal, retry: Retry? = nil)
    }

    enum Retry: Equatable {
        case check(String)
        case ask(JoinRequest)
    }

    /// A failure's one way on.
    enum NextStep: Equatable {
        /// The code is spent or was the wrong one: the scanner again, for the new code.
        case scanAgain
        /// The network failed: the same step again.
        case tryAgain(Phase)
        /// The way on is elsewhere (the title or its line says where): back to the Passport.
        case ok
    }

    /// A failure while checking the scanned code says so: nothing was sent yet.
    static func refusalTitle(_ refusal: JoinRefusal, retry: Retry?) -> String {
        if refusal == .failed, case .check = retry { return JoinWording.checkFailed }
        return JoinWording.refusal(refusal)
    }

    static func nextStep(_ phase: Phase) -> NextStep? {
        switch phase {
        case .notFinished:
            return .scanAgain
        case .stopped:
            // The scanner waits while the person asks the new device for a code (the line says
            // to); it reads the code as soon as it shows.
            return .scanAgain
        case .unconfirmed:
            // Nothing to do here: the new device finishes, or shows its card again, by itself.
            return .ok
        case .refused(let refusal, let retry):
            switch refusal {
            case .expired, .used, .otherAccount:
                return .scanAgain
            case .offline, .failed:
                switch retry {
                case .check(let text): return .tryAgain(.checking(text))
                case .ask(let request): return .tryAgain(.ask(request))
                case nil: return .scanAgain
                }
            case .tooManyDevices, .notSetUp, .signedOut:
                return .ok
            }
        case .checking, .ask, .sending, .done:
            return nil
        }
    }

    let service: any PassportService
    @State var phase: Phase
    /// The Passport is a form sheet over a wide screen: this one is a form sheet over it, sized to
    /// its content, never a bottom sheet under it.
    var isRegular = false
    let onDone: () -> Void
    /// Scan Again: this sheet closes, then the scanner opens (`PassportCoordinator.scanAgain`).
    var onScanAgain: () -> Void = {}
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var height: CGFloat = 300
    @State private var isAuthorizing = false
    @State private var work: Task<Void, Never>?

    var body: some View {
        ScrollView {
            ZStack {
                VStack(spacing: Spacing.m) {
                    content
                }
                // Under Reduce Motion a new state replaces the old in place by a crossfade, and
                // nothing moves or resizes (ui-motion §4.4).
                .id(reduceMotion ? phaseStep : 0)
                .transition(reduceMotion ? .opacity.animation(Motion.crossfadeAnimation) : .identity)
            }
            .padding(Spacing.l)
            // On a wide screen the button keeps a column's width, as the Passport's others.
            .passportColumn()
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(idealHeight: isRegular ? height : nil)
        .paperSheet()
        .modifier(JoinAllowSizing(isRegular: isRegular, height: height))
        .interactiveDismissDisabled(isSending)
        .animation(JoinMotion.layout(reduceMotion: reduceMotion), value: phase)
        .task(id: checkingText) {
            // A code just scanned (or Try Again): checked here, with the sheet already up.
            guard let text = checkingText else { return }
            do throws(JoinRefusal) {
                let request = try await service.inspectJoin(text: text)
                guard !Task.isCancelled else { return }
                phase = .ask(request)
            } catch {
                if !Task.isCancelled { phase = .refused(error, retry: .check(text)) }
            }
        }
        .onDisappear { work?.cancel() }
        .onChange(of: phase) { _, new in
            // The result ends a wait the person watched (ui-motion §4.5).
            switch new {
            case .done(let isPad):
                Haptic.success.play()
                AccessibilityNotification.Announcement(JoinWording.done(isPad: isPad)).post()
            case .notFinished, .stopped, .refused: Haptic.failed.play()
            case .unconfirmed(let isPad):
                // Not a failure: the wait ended with no word. Its words are heard, as Done's are.
                AccessibilityNotification.Announcement(JoinWording.unconfirmed(isPad: isPad)).post()
            default: break
            }
        }
    }

    private var isSending: Bool { if case .sending = phase { true } else { false } }
    /// Which state shows, for Reduce Motion's crossfade.
    private var phaseStep: Int {
        switch phase {
        case .checking: 1
        case .ask: 2
        case .sending: 3
        case .done: 4
        case .notFinished: 5
        case .refused: 6
        case .unconfirmed: 7
        case .stopped: 8
        }
    }
    private var checkingText: String? { if case .checking(let text) = phase { text } else { nil } }

    @ViewBuilder private var content: some View {
        switch phase {
        case .checking:
            // The spinner is the state (concise text: no line for a moment's wait); VoiceOver
            // hears what it is.
            ProgressView().frame(minHeight: 120)
                .accessibilityLabel(JoinWording.checkingCode)
        case .ask(let request):
            title(JoinWording.allowTitle(isPad: request.isPad))
            Text(JoinWording.allowLine).font(.body).foregroundStyle(Style.inkSecondary).multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Button { start(request) } label: { PassportButtonLabel(title: JoinWording.allow, isBusy: isAuthorizing) }
                .passportMainButton()
                .disabled(isAuthorizing)
                .accessibilityIdentifier("joinAllow")
            Button(JoinWording.cancel) { onDone() }
                .font(.body).foregroundStyle(Style.ink).frame(minHeight: 44)
                .disabled(isAuthorizing)
                .accessibilityIdentifier("joinAllowCancel")
        case .sending(let request):
            ProgressView()
            title(JoinWording.sending(isPad: request.isPad))
        case .done(let isPad):
            Image(systemName: Glyph.checked.rawValue).font(.title).foregroundStyle(Style.accent)
                .transition(.opacity).accessibilityHidden(true)
            title(JoinWording.done(isPad: isPad))
        case .notFinished(let isPad):
            title(JoinWording.notFinished(isPad: isPad))
            line(JoinWording.notFinishedLine(isPad: isPad))
            nextButtons
        case .stopped(let isPad):
            title(JoinWording.stopped(isPad: isPad))
            line(JoinWording.stoppedLine(isPad: isPad))
            nextButtons
        case .unconfirmed(let isPad):
            title(JoinWording.unconfirmed(isPad: isPad))
            line(JoinWording.unconfirmedLine(isPad: isPad))
            nextButtons
        case .refused(let refusal, let retry):
            title(Self.refusalTitle(refusal, retry: retry))
            if let text = JoinWording.refusalLine(refusal) { line(text) }
            nextButtons
        }
    }

    private func line(_ text: String) -> some View {
        Text(text).font(.body).foregroundStyle(Style.inkSecondary).multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("joinAllowLine")
    }

    /// The failure's way on, and Done under it when the way on is here.
    @ViewBuilder private var nextButtons: some View {
        switch Self.nextStep(phase) {
        case .scanAgain:
            Button { onScanAgain() } label: { PassportButtonLabel(title: JoinWording.scanAgain) }
                .passportMainButton()
                .accessibilityIdentifier("joinAllowScanAgain")
            closeButton
        case .tryAgain(let again):
            Button { phase = again } label: { PassportButtonLabel(title: JoinWording.tryAgain) }
                .passportMainButton()
                .accessibilityIdentifier("joinAllowTryAgain")
            closeButton
        case .ok, nil:
            okButton
        }
    }

    private var closeButton: some View {
        Button(JoinWording.close) { onDone() }
            .font(.body).foregroundStyle(Style.ink).frame(minHeight: 44)
            .accessibilityIdentifier("joinAllowClose")
    }

    private func title(_ text: String) -> some View {
        Text(text).font(.title3.weight(.semibold)).foregroundStyle(Style.ink).multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier("joinAllowTitle")
    }

    private var okButton: some View {
        Button { onDone() } label: { PassportButtonLabel(title: JoinWording.ok) }
            .passportMainButton()
            .accessibilityIdentifier("joinAllowOK")
    }

    private func start(_ request: JoinRequest) {
        guard !isAuthorizing, work == nil else { return }
        isAuthorizing = true
        work = Task { await allow(request) }
    }

    private func allow(_ request: JoinRequest) async {
        let confirmed = await Self.confirmOwner()
        isAuthorizing = false
        guard confirmed, !Task.isCancelled else {
            work = nil
            return
        }
        phase = .sending(request)
        do throws(JoinRefusal) {
            let outcome = try await service.allowJoin(request)
            guard !Task.isCancelled else { return }
            switch outcome {
            case .done:
                phase = .done(isPad: request.isPad)
                // Long enough to read; VoiceOver hears it whole first.
                try? await Task.sleep(for: .seconds(Self.doneHold))
                if !Task.isCancelled, case .done = phase { onDone() }
            case .notFinished:
                phase = .notFinished(isPad: request.isPad)
            case .stopped:
                phase = .stopped(isPad: request.isPad)
            case .unconfirmed:
                phase = .unconfirmed(isPad: request.isPad)
            }
        } catch {
            // Try Again asks again (and confirms the owner again).
            work = nil
            if !Task.isCancelled { phase = .refused(error, retry: .ask(request)) }
        }
    }

    /// How long "set up" shows before the sheet closes. Captures (`-PlainJoinHoldDone`, Debug)
    /// keep it, so the screen is shot at rest, not mid-close.
    private static var doneHold: TimeInterval {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-PlainJoinHoldDone") { return 60 }
        #endif
        return UIAccessibility.isVoiceOverRunning ? 3 : 1.2
    }

    /// Face ID, Touch ID or the passcode. A device with no passcode: the Allow tap is the
    /// confirmation (it already gives everything to whoever holds it unlocked).
    static func confirmOwner() async -> Bool {
        #if DEBUG
        // UI tests and captures: no Face ID sheet to pass.
        if ProcessInfo.processInfo.arguments.contains("-PlainJoinSkipAuth") { return true }
        #endif
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            return (error as? LAError)?.code == .passcodeNotSet
        }
        return (try? await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: JoinWording.allowReason)) == true
    }
}
/// The question's size: on a phone a sheet as tall as its content (it can grow to large); over a
/// form sheet on a wide screen a form sheet as tall as its content, so it sits over the Passport
/// and not under it.
private struct JoinAllowSizing: ViewModifier {
    let isRegular: Bool
    let height: CGFloat

    func body(content: Content) -> some View {
        if isRegular {
            content.presentationSizing(.form.fitted(horizontal: false, vertical: true))
        } else {
            content.presentationDetents([.height(height), .large])
        }
    }
}
#endif
