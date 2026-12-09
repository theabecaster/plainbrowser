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
    static let bringing = String(localized: "Bringing your messages")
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

    static let ok = String(localized: "OK")

    static func refusal(_ refusal: JoinRefusal) -> String {
        switch refusal {
        case .otherAccount: String(localized: "This code is for another account.")
        case .expired: String(localized: "This code has expired.")
        case .used: String(localized: "This code was already used.")
        case .tooManyDevices: String(localized: "Messages is on too many devices.")
        case .notSetUp: String(localized: "Finish setting up Messages here first.")
        case .signedOut: String(localized: "Sign in to Messages first.")
        case .offline: String(localized: "You're offline.")
        case .failed: String(localized: "Couldn't send. Try again.")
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

/// The new device's code (§4.2): Cancel, the title, the code, one line. The code is live while
/// the screen shows; it changes by a crossfade only. Leaving the screen ends it.
struct JoinCodeView: View {
    let service: any PassportService
    let onDone: () -> Void
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @State private var image: UIImage?

    private var isPad: Bool { UIDevice.current.userInterfaceIdiom == .pad }

    var body: some View {
        NavigationStack {
            GeometryReader { proxy in
                let side = min(proxy.size.width - 2 * Spacing.l, proxy.size.height * 0.5, 320)
                VStack(spacing: Spacing.l) {
                    Spacer(minLength: Spacing.m)
                    Text(JoinWording.scanThisCode)
                        .font(.title2.weight(.semibold))
                        .foregroundStyle(Style.ink)
                        .multilineTextAlignment(.center)
                        .accessibilityAddTraits(.isHeader)
                    codeArea(side: side)
                    Text(line)
                        .font(.body)
                        .foregroundStyle(Style.inkSecondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: 360)
                        .contentTransition(.opacity)
                        .accessibilityIdentifier("joinCodeLine")
                    Spacer(minLength: Spacing.m)
                }
                .padding(.horizontal, Spacing.l)
                .frame(width: proxy.size.width, height: proxy.size.height)
                .animation(reduceMotion ? Motion.crossfadeAnimation : Motion.content, value: phaseKey)
            }
            .paperSheet()
            .sheetTitle("", leading: {
                Button(JoinWording.cancel) { close() }
                    .accessibilityIdentifier("joinCodeCancel")
            }, trailing: { EmptyView() })
        }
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
        .onChange(of: service.account.isReady) { _, ready in if ready { close() } }
    }

    private func close() {
        UIApplication.shared.isIdleTimerDisabled = false
        onDone()
    }

    /// Which content shows, for the crossfade: the code, its replacement, or a state.
    private var phaseKey: String {
        switch service.joinCode {
        case .code(_, let generation, _): "code\(generation)"
        case .bringing: "bringing"
        default: "wait"
        }
    }

    private var line: String {
        switch service.joinCode {
        case .offline: return JoinWording.offline
        case .unreachable: return JoinWording.unreachable
        case .tooManyCodes: return JoinWording.tooManyCodes
        case .code(_, _, true): return JoinWording.codeFailed
        case .bringing: return ""
        default:
            return service.joinAvailability == .update ? JoinWording.codeLineUpdate : JoinWording.codeLine
        }
    }

    @ViewBuilder private func codeArea(side: CGFloat) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: PassportCardMetrics.radius, style: .continuous)
                .fill(Color(uiColor: BrandArt.paperField))
            switch service.joinCode {
            case .bringing:
                VStack(spacing: Spacing.m) {
                    ProgressView()
                    Text(JoinWording.bringing).font(.headline).foregroundStyle(Style.ink)
                }
                .transition(.opacity)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("joinBringing")
            case .code(let text, let generation, _):
                Group {
                    if let image {
                        Image(uiImage: image).interpolation(.none)
                            .opacity(isDimmed ? 0.35 : 1)
                    } else {
                        ProgressView()
                    }
                }
                .id(generation)
                .transition(.opacity)
                .task(id: text) { await render(text, side: side) }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(JoinWording.codeSpoken)
                .accessibilityHint(service.joinAvailability == .update ? JoinWording.codeLineUpdate : JoinWording.codeLine)
                .accessibilityIdentifier("joinCode")
            default:
                ProgressView().transition(.opacity)
            }
        }
        .frame(width: side, height: side)
        .environment(\.colorScheme, .light)
    }

    private var isDimmed: Bool {
        switch service.joinCode {
        case .offline, .unreachable, .tooManyCodes: true
        default: false
        }
    }

    private func render(_ text: String, side: CGFloat) async {
        let pixels = Int((side * displayScale).rounded(.down))
        let scale = displayScale
        // Off the main thread (the main thread is for UI only).
        let rendered = await Task.detached(priority: .userInitiated) { PassportQR.render(text, sidePixels: pixels) }.value
        guard !Task.isCancelled, let rendered else { return }
        image = UIImage(cgImage: rendered.image, scale: scale, orientation: .up)
    }
}

/// The question a scan opens, as the Passport presents it.
struct JoinAllowSheet: Identifiable {
    let id = UUID()
    let phase: JoinAllowView.Phase
}

/// The old device's question after a scan (§4.2), and what follows Allow: sending, then done or
/// not finished. A refusal is one line with OK.
struct JoinAllowView: View {
    enum Phase: Equatable {
        case ask(JoinRequest)
        case sending(JoinRequest)
        case done(isPad: Bool)
        case notFinished(isPad: Bool)
        case refused(JoinRefusal)
    }

    let service: any PassportService
    @State var phase: Phase
    let onDone: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var height: CGFloat = 300

    var body: some View {
        VStack(spacing: Spacing.m) {
            content
        }
        .padding(Spacing.l)
        .frame(maxWidth: .infinity)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
        .paperSheet()
        .presentationDetents([.height(height)])
        .interactiveDismissDisabled(isSending)
        .animation(reduceMotion ? Motion.crossfadeAnimation : Motion.content, value: phase)
        .onChange(of: phase) { _, new in
            // The result ends a wait the person watched (ui-motion §4.5).
            switch new {
            case .done: Haptic.success.play()
            case .notFinished, .refused: Haptic.failed.play()
            default: break
            }
        }
    }

    private var isSending: Bool { if case .sending = phase { true } else { false } }

    @ViewBuilder private var content: some View {
        switch phase {
        case .ask(let request):
            title(JoinWording.allowTitle(isPad: request.isPad))
            Text(JoinWording.allowLine).font(.body).foregroundStyle(Style.inkSecondary).multilineTextAlignment(.center)
            Button { Task { await allow(request) } } label: { PassportButtonLabel(title: JoinWording.allow) }
                .passportMainButton()
                .accessibilityIdentifier("joinAllow")
            Button(JoinWording.cancel) { onDone() }
                .font(.body).foregroundStyle(Style.ink).frame(minHeight: 44)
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
            okButton
        case .refused(let refusal):
            title(JoinWording.refusal(refusal))
            okButton
        }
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

    private func allow(_ request: JoinRequest) async {
        guard await Self.confirmOwner() else { return }
        phase = .sending(request)
        do throws(JoinRefusal) {
            let outcome = try await service.allowJoin(request)
            switch outcome {
            case .done:
                phase = .done(isPad: request.isPad)
                try? await Task.sleep(for: .seconds(1))
                onDone()
            case .notFinished:
                phase = .notFinished(isPad: request.isPad)
            }
        } catch {
            phase = .refused(error)
        }
    }

    /// Face ID, Touch ID or the passcode. A device with no passcode: the Allow tap is the
    /// confirmation (it already gives everything to whoever holds it unlocked).
    static func confirmOwner() async -> Bool {
        if ProcessInfo.processInfo.arguments.contains("-PlainJoinSkipAuth") { return true }
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            return (error as? LAError)?.code == .passcodeNotSet
        }
        return (try? await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: JoinWording.allowReason)) == true
    }
}
#endif
