#if os(iOS)
import BrowserCore
import DesignSystem
import ImageIO
import Messages
import PerfSignposts
import PhotosUI
import SwiftUI
import UIKit

/// The Passport (docs/research/messages.md §7): signed out it is the offer and the sign-up;
/// signed in, the card and everything that acts on the account. It lives behind the avatar in
/// Messages, never in Settings.
public struct PassportView: View {
    @Bindable var coordinator: PassportCoordinator
    var onDone: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The window's own width class: the Passport's form sheet reports a compact width inside it
    /// on an iPad, so a sheet over it reads the window's to know it is over a form sheet. Nil
    /// until the window has said: the join question and the scanner wait for it, since a sheet
    /// sized for the wrong width keeps that size (an iPad's question opened at launch filled a
    /// whole form sheet).
    @State private var windowIsRegular: Bool?

    /// Which of the Passport's screens shows, for the crossfade between them. Each screen keeps
    /// its own identity, so the one leaving is never redrawn as another (review round 1).
    private enum Screen: Equatable { case loading, signIn, notifications, home, banned }

    /// The screen the account's state asks for.
    private var screen: Screen {
        switch coordinator.flow.stage {
        case .home: .home
        case .loading: .loading
        case .notifications: .notifications
        case .stopped where coordinator.flow.isBanned: .banned
        default: .signIn
        }
    }

    /// Two screens never show their words over each other (docs/ui-motion.md §4.2): the leaving
    /// one's ink goes first, the arriving one fades in as it clears. Reduce Motion: the same order
    /// in plain fades (`PassportMotion.still`).
    private var swap: AnyTransition {
        reduceMotion ? PassportMotion.still : .asymmetric(
            insertion: .opacity.animation(Motion.modeChange.delay(PassportMotion.partOut)),
            removal: .opacity.animation(.easeOut(duration: PassportMotion.partOut))
        )
    }

    public init(coordinator: PassportCoordinator, onDone: @escaping () -> Void) {
        self.coordinator = coordinator
        self.onDone = onDone
    }

    public var body: some View {
        NavigationStack(path: $coordinator.path) {
            // Signing in to the Passport and out of it is a change of the whole sheet: the screens
            // cross where they stand (the card going with the signed-in one, the conversation
            // arriving with the sign-in), never a cut (owner, 2026-12-08). So is the print handing
            // over to the Turn On card, and the card to the Passport.
            ZStack {
                switch screen {
                case .home:
                    Group {
                        if coordinator.root == .addFriends {
                            AddFriendsView(coordinator: coordinator, onDone: onDone)
                        } else {
                            PassportHomeView(coordinator: coordinator, onDone: onDone)
                        }
                    }
                    .transition(swap)
                case .loading:
                    Color.clear.paperSheet().sheetTitle(String(localized: "Passport"), onDone: onDone).transition(swap)
                case .banned:
                    PassportBannedView(coordinator: coordinator, onDone: onDone).transition(swap)
                case .notifications:
                    PassportNotificationsPage(flow: coordinator.flow).transition(swap)
                case .signIn:
                    PassportSignUpView(flow: coordinator.flow, onDone: onDone).transition(swap)
                }
            }
            // The transitions carry their own timing; this makes the change one transaction.
            .animation(reduceMotion ? Motion.crossfadeAnimation : Motion.modeChange, value: screen)
            // The paper stays while the screens cross over it: only their ink fades, never the
            // sheet to white.
            .background { SheetGround().ignoresSafeArea() }
            // The sheet already ends at the keyboard: no screen of the stack makes room for it
            // again, least of all as the sheet is dragged (`KeyboardFittingSheet`).
            .keyboardFittedPage()
            .navigationDestination(for: PassportCoordinator.Route.self) { route in
                Group {
                    switch route {
                    case .addFriends: AddFriendsView(coordinator: coordinator)
                    case .profile: ProfileEditView(coordinator: coordinator)
                    case .notices:
                        if let notices = coordinator.notices {
                            NoticesView(center: notices, environment: coordinator.environment) {
                                coordinator.path.removeAll { $0 == .notices }
                            }
                            .environment(\.openURL, coordinator.noticesOpenURL)
                        }
                    }
                }
                .keyboardFittedPage()
            }
        }
        .tint(Style.accent)
        .overlay(alignment: .bottom) { toast }
        .sheet(item: $coordinator.found) { model in
            FoundCardView(model: model, coordinator: coordinator, n: nil)
        }
        .sheet(isPresented: $coordinator.showsMyCode) { MyCodeView(coordinator: coordinator) }
        .sheet(isPresented: $coordinator.showsJoinCode) {
            JoinCodeView(service: coordinator.service) { coordinator.showsJoinCode = false }
        }
        .sheet(item: windowIsRegular == nil ? .constant(nil) : $coordinator.joinAllow, onDismiss: { coordinator.joinAllowDismissed() }) { sheet in
            JoinAllowView(
                service: coordinator.service, phase: sheet.phase, isRegular: windowIsRegular == true,
                onDone: { coordinator.joinAllow = nil }, onScanAgain: { coordinator.scanAgain() }
            )
        }
        .sheet(item: $coordinator.entry) { entry in
            PassportEntryHost(entry: entry).ignoresSafeArea()
        }
        // The window's width, not the sheet's: on an iPad the scanner belongs to the Passport's
        // form sheet, never over the whole screen.
        .modifier(ScannerByWindowWidth(coordinator: coordinator, windowIsRegular: $windowIsRegular))
        .onAppear {
            coordinator.flow.opened()
            coordinator.home.opened()
            // The codes other devices show now (a device opening Plain after the event).
            coordinator.service.refreshLiveJoins()
        }
        .onDisappear { coordinator.flow.closing() }
        .onChange(of: coordinator.flow.isBanned, initial: true) { _, banned in
            if banned { coordinator.showBanNotice() }
        }
        // One of Plain's places once signed in; the sign-up has the intro's score.
        .accessibilityIdentifier("passport")
    }

    @ViewBuilder private var toast: some View {
        if let toast = coordinator.toast {
            HStack(spacing: Spacing.s) {
                Text(toast.message).font(.subheadline).foregroundStyle(Color(uiColor: Palette.textPrimary))
                if toast.opensSettings {
                    Button("Settings") { coordinator.openSettings() }
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color(uiColor: Palette.accentOnGlass))
                        .accessibilityIdentifier("passportToastButton")
                }
            }
            .padding(.horizontal, Spacing.l)
            .frame(minHeight: Metrics.tapTarget)
            .glassEffect(.regular.interactive(), in: .capsule)
            .padding(.bottom, Spacing.xl)
            .transition(.opacity.combined(with: .offset(y: 8)))
            .accessibilityIdentifier("passportToast")
        }
    }
}

/// The scanner by the window's width, and the reader that learns it: the Passport's wiring, one
/// piece, so a test holds the very one the Passport uses (ScannerPresentationWidthTests).
struct ScannerByWindowWidth: ViewModifier {
    @Bindable var coordinator: PassportCoordinator
    @Binding var windowIsRegular: Bool?

    func body(content: Content) -> some View {
        content
            .modifier(ScannerPresentation(
                coordinator: coordinator, isCompact: ScannerPresentation.coversScreen(windowIsRegular: windowIsRegular == true),
                ready: windowIsRegular != nil
            ))
            .background { WindowWidthClassReader { windowIsRegular = $0 } }
    }
}

/// The scanner over the Passport: full screen in a compact width, a form sheet in a regular one
/// (share-profile §6.3).
struct ScannerPresentation: ViewModifier {
    @Bindable var coordinator: PassportCoordinator
    var isCompact: Bool
    /// The window's width is known: until then the scanner waits (`windowIsRegular`).
    var ready = true

    /// Full screen only in a compact window (an iPhone); a sheet the size of a form otherwise.
    static func coversScreen(windowIsRegular: Bool) -> Bool { !windowIsRegular }

    /// Both presentations always stand, and the width only picks which one shows. Never a branch
    /// around `content`: a width that changed (the first report, once the Passport has come in, or
    /// an iPad window resized) would rebuild the whole Passport, and every sheet open over it (the
    /// new phone's code) would come up again in its first state (matrix-r, iPad mini).
    func body(content: Content) -> some View {
        content
            .fullScreenCover(isPresented: shown(isCompact), onDismiss: { coordinator.scannerDismissed() }) {
                PassportScannerView(coordinator: coordinator)
            }
            .sheet(isPresented: shown(!isCompact), onDismiss: { coordinator.scannerDismissed() }) {
                PassportScannerView(coordinator: coordinator).presentationSizing(.form)
            }
    }

    private func shown(_ fits: Bool) -> Binding<Bool> {
        ready && fits ? $coordinator.showsScanner : .constant(false)
    }
}

/// Reports whether the window (not the sheet the view sits in) has a regular width, once the
/// Passport's own presentation has ended, and then whenever it changes (a window resized on an
/// iPad). Not before: a sheet asked for while the Passport was still sliding in (a join question
/// opened with it) came up a whole form sheet tall on the iPad mini, even with the width known
/// (matrix-n), so the first report also says the Passport has settled.
struct WindowWidthClassReader: UIViewRepresentable {
    let onChange: (Bool) -> Void

    func makeUIView(context: Context) -> ReaderView { ReaderView(onChange: onChange) }
    func updateUIView(_ view: ReaderView, context: Context) { view.onChange = onChange }

    final class ReaderView: UIView {
        var onChange: (Bool) -> Void
        private var registration: (any UITraitChangeRegistration)?
        private weak var registeredWindow: UIWindow?

        init(onChange: @escaping (Bool) -> Void) {
            self.onChange = onChange
            super.init(frame: .zero)
            isUserInteractionEnabled = false
            isHidden = true
        }

        @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if let registration { registeredWindow?.unregisterForTraitChanges(registration) }
            registration = nil
            registeredWindow = window
            guard let window else { return }
            if let transition = owningController?.transitionCoordinator {
                transition.animate(alongsideTransition: nil) { [weak self] _ in
                    guard let self, let window = self.window else { return }
                    self.report(window)
                }
            } else {
                report(window)
            }
            registration = window.registerForTraitChanges([UITraitHorizontalSizeClass.self]) { [weak self] (window: UIWindow, _) in
                self?.report(window)
            }
        }

        /// The controller this view belongs to: its transition, while it runs, is the Passport's.
        private var owningController: UIViewController? {
            var responder: UIResponder? = next
            while let current = responder {
                if let controller = current as? UIViewController { return controller }
                responder = current.next
            }
            return nil
        }

        /// After the pass that moved it: never a state change in the middle of a view update.
        private func report(_ window: UIWindow) {
            let regular = window.traitCollection.horizontalSizeClass == .regular
            Task { @MainActor [weak self] in self?.onChange(regular) }
        }
    }
}

/// Another lane's screen, shown as it is.
private struct PassportEntryHost: UIViewControllerRepresentable {
    let entry: PassportEntry
    func makeUIViewController(context: Context) -> UIViewController { entry.makeViewController() }
    func updateUIViewController(_ controller: UIViewController, context: Context) {}
}

// MARK: - Home

/// The signed-in Passport: the card (tap to flip), who scanned it, then rows on the thing they
/// act on. Sign Out is the last row; Delete Account, quiet red words apart from it, ends the screen.
struct PassportHomeView: View {
    @Bindable var coordinator: PassportCoordinator
    var onDone: () -> Void


    @State private var showsBack = false
    @State private var tilt = PassportTilt()
    /// Sign Out's or Delete Account's confirmation, when one is up: one at a time, and never
    /// beside Start Fresh's confirmation or the code alert (`ask(_:)`).
    @State private var leaveQuestion = PassportLeaveQuestion()
    /// Start Fresh's button is on the screen: its confirmation hangs on it.
    @State private var startFreshShown = false
    /// Start Fresh was asked from outside while its button was off the screen: asked when it
    /// comes on.
    @State private var startFreshPending = false
    /// The form Start Fresh's question came up in (Plain's own question at the accessibility
    /// text sizes), held while it is up; nil when it is not (`AccessibleQuestion`).
    @State private var startFreshAsAlert: Bool?
    /// Sign Out's and Delete Account's questions, while up: Plain's own question at the
    /// accessibility sizes (`AccessibleQuestion`).
    @State private var signOutAsAlert: Bool?
    @State private var deleteAsAlert: Bool?
    /// Plain's own question is up (any of the three): the Passport's colors go quiet under it.
    private var questionIsUp: Bool {
        startFreshAsAlert == true || (leaveQuestion.up == .signOut && signOutAsAlert == true) || (leaveQuestion.up == .delete && deleteAsAlert == true)
    }
    @State private var cardWidth: CGFloat = 354
    /// The last account on the card, for the moment the screen leaves after a sign-out.
    @State private var leavingAccount: MessagesAccount?
    @State private var leavingProfile: MessagesProfile?
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var home: PassportHomeModel { coordinator.home }

    var body: some View {
        ScrollViewReader { proxy in
            List {
                // A phone without the account key (docs/research/new-device-keys.md §3): what is
                // happening and the one action, first on the screen, above the card, so it is never
                // under the fold or mistaken for one more row.
                if let setup = home.setup {
                    Section {
                        setupRows(setup)
                    } footer: {
                        if let line = home.setUpLine { Text(line).foregroundStyle(Style.inkSecondary) }
                    }
                    .paperRows()
                    .animation(PassportMotion.layout(reduceMotion: reduceMotion), value: setup)
                }

                // Another device of the account shows a code (key-recovery-design §4.1): one row, the
                // way to the scanner, for as long as the code is live.
                if home.setup == nil, home.account != nil, let join = coordinator.service.pendingJoins.first {
                    Section {
                        Button { coordinator.scanJoinCode() } label: {
                            row(JoinWording.scanRow(isPad: join.isPad), Glyph.scanCode.rawValue)
                        }
                        .accessibilityIdentifier("passportJoinScan")
                    }
                    .paperRows()
                    .transition(.opacity)
                }

                Section {
                    VStack(spacing: Spacing.m) {
                        // Signed out, the account goes before the screen does: the card it had stays
                        // while this screen crossfades away (`PassportView.shown`), never a gap.
                        if PassportFlipProbe.withoutCard {
                            // The probe's A/B of the opening: the card's place, empty.
                            Color.clear.frame(width: cardWidth, height: PassportCardMetrics.size(width: cardWidth).height)
                        } else if let account = home.account ?? leavingAccount {
                            PassportCard(
                                face: PassportCardFace(account), codeOf: { home.code }, environment: coordinator.environment, width: cardWidth,
                                showsBack: $showsBack, tilt: tilt, codeRenews: { home.codeRenewsOnShow }, codeLife: { home.codeLifeLeft },
                                prepareCode: { home.prepareCodeForShow() }
                            )
                        }
                        if PassportFlipProbe.isEnabled { PassportFlipProbeLabel() }
                        // My Code shows the same row while it is up: one scan, one row.
                        if let scan = home.scan, !coordinator.showsMyCode {
                            ScanRow(scan: scan, home: home).frame(width: cardWidth)
                                .transition(ScanRow.arrival(reduceMotion: reduceMotion))
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .animation(PassportMotion.layout(reduceMotion: reduceMotion), value: home.scan)
                    .listRowInsets(EdgeInsets(top: Spacing.s, leading: 0, bottom: Spacing.s, trailing: 0))
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                }

                // The card's text is a fixed object's; at the accessibility sizes these rows say it
                // in type that grows and wraps.
                if typeSize.isAccessibilitySize, let account = home.account ?? leavingAccount {
                    Section {
                        LabeledContent("Username", value: "@" + (account.handle ?? ""))
                        LabeledContent("Member Since", value: PassportCardText.memberSinceDate(account.createdAt))
                        LabeledContent("Number", value: PassportCardText.number(account.memberNumber))
                    }
                    .paperRows()
                }

                Section {
                    NavigationLink(value: PassportCoordinator.Route.profile) {
                        disclosing {
                            HStack(spacing: Spacing.m) {
                                PassportAvatar(photo: profile.photoJPEG, name: displayName, size: 44)
                                VStack(alignment: .leading, spacing: Spacing.xs) {
                                    Text(profile.name.isEmpty ? ProfileEditView.title : profile.name)
                                    Text("Friends see this.").font(.footnote).foregroundStyle(Style.inkSecondary)
                                }
                            }
                        }
                    }
                    .navigationLinkIndicatorVisibility(.hidden)
                    .accessibilityIdentifier("passportProfile")
                }
                .paperRows()

                // Every way to add someone is one screen (docs/research/add-friends-redesign.md); it
                // needs this phone's keys, so it waits for the setup above. Sites shares its card.
                if home.setup == nil || !sites.isEmpty {
                    Section {
                        if home.setup == nil {
                            NavigationLink(value: PassportCoordinator.Route.addFriends) {
                                disclosing {
                                    LabeledContent {
                                        if !home.incomingRequests.isEmpty {
                                            Text("\(home.incomingRequests.count)").monospacedDigit()
                                                .accessibilityLabel(AddFriendsWording.requestCount(home.incomingRequests.count))
                                        }
                                    } label: { row(AddFriendsWording.title, Glyph.addFriend.rawValue) }
                                }
                            }
                            .navigationLinkIndicatorVisibility(.hidden)
                            .accessibilityIdentifier("passportAddFriends")
                        }
                        ForEach(sites, id: \.placeMarkID) { entryRow($0) }
                    }
                    .paperRows()
                }

                // Notices: only while the account has an entry (design §4); no row, no empty state,
                // for everyone else. No count or dot: the toast told what was new.
                if let notices = coordinator.notices, notices.showsRow {
                    Section {
                        NavigationLink(value: PassportCoordinator.Route.notices) {
                            disclosing { row(NoticeWording.title, Glyph.notices.rawValue) }
                        }
                        .navigationLinkIndicatorVisibility(.hidden)
                        .accessibilityIdentifier("passportNotices")
                    }
                    .paperRows()
                    .transition(.opacity)
                }

                if !privacyEntries.isEmpty || notificationsValue != nil {
                    Section {
                        // Each row's identity in the list is its place id, the id `placeMarkRow`
                        // gives it: a scroll to a row the list has not made yet (below the fold)
                        // finds it by that id.
                        ForEach(privacyEntries, id: \.placeMarkID) { entryRow($0) }
                        // Only when notifications can't arrive as asked: the row is the way back. Not
                        // asked yet, it asks; after a no, Plain's notification settings.
                        if let value = notificationsValue {
                            Button {
                                if coordinator.notifications == .notAsked {
                                    Task { await coordinator.turnOnNotifications() }
                                } else {
                                    PassportNotifications.openSettings()
                                }
                            } label: {
                                LabeledContent { Text(value) } label: { row(String(localized: "Notifications"), "bell") }
                            }
                            .accessibilityIdentifier("passportNotifications")
                            // The same place as the privacy rows' Notifications, when they leave it
                            // out (Neon #6).
                            .placeMarkRow("passport.notifications")
                            .paperRows()
                        }
                    }
                    // Each row has its paper last, over `placeMarkRow`: the ground set inside that
                    // does not show, and the rows stood white beside Add Friends.
                }

                Section {
                    Button { ask(.signOut) } label: {
                        HStack {
                            Text("Sign Out")
                            Spacer()
                            if home.leaving == .signOut { ProgressView() }
                        }
                    }
                    .accessibilityIdentifier("passportSignOut")
                    .disabled(leavesDisabled)
                    // Its own paper (`placeMarkRow`), in place of the section's.
                    .placeMarkRow("passport.signOut")
                    .paperRows()
                    // Outside `.disabled`, so the question never takes the row's disabled state; on a
                    // wide screen it points at the row that asked (owner, 2026-12-09).
                    .accessibleQuestion(home.signOutMessage(device: deviceName), isPresented: confirmationBinding(.signOut), asAlert: $signOutAsAlert) {
                        Button("Sign Out", role: .destructive) { Task { await home.signOut() } }
                    }
                    // Whether its control is on the screen (`PassportLeaveQuestion`).
                    .onAppear { leaveQuestion.shown(.signOut) }
                    .onDisappear { leaveQuestion.left(.signOut) }
                } footer: {
                    // Delete Account (owner, 2026-12-09: "more elegant… a text-only button… the text
                    // can be red"): quiet red words, last on the screen and apart from Sign Out,
                    // centered under the cards, as the card at the top is. Never in a menu: App Store
                    // 5.1.1(v) asks for it in the app, where people look for it. In the footer, not a
                    // row: a row's button takes taps across the row's whole width; here only the words
                    // and their margin do.
                    VStack(spacing: Spacing.xs) {
                        Button { ask(.delete) } label: {
                            Text("Delete Account")
                                // The wait shows beside the words, so they never move.
                                .overlay(alignment: .leading) {
                                    if home.leaving == .delete {
                                        ProgressView().controlSize(.small).fixedSize()
                                            .alignmentGuide(.leading) { $0[.trailing] + Spacing.s }
                                    }
                                }
                        }
                        .buttonStyle(QuietDestructiveButtonStyle())
                        .accessibilityLabel(Text("Delete Account"))
                        .accessibilityIdentifier("passportDelete")
                        .disabled(leavesDisabled)
                        .placeMarkInline("passport.deleteAccount")
                        .accessibleQuestion(PassportHomeModel.deleteMessage, isPresented: confirmationBinding(.delete), asAlert: $deleteAsAlert) {
                            Button("Delete Account", role: .destructive) { Task { await home.deleteAccount() } }
                        }
                        .onAppear { leaveQuestion.shown(.delete) }
                        .onDisappear { leaveQuestion.left(.delete) }
                        if let line = home.leaveLine {
                            Text(line)
                                .font(.footnote)
                                .foregroundStyle(Style.inkSecondary)
                                .multilineTextAlignment(.center)
                                .accessibilityIdentifier("passportLeaveLine")
                        }
                    }
                    .frame(maxWidth: .infinity)
                    // Apart from Sign Out, so a tap meant for it never lands here.
                    .padding(.top, Spacing.xl * 2)
                    .padding(.bottom, Spacing.l)
                }
                // Sign Out draws its own paper (`placeMarkRow`).
            }
            // Each confirmation hangs on the control that asked (Sign Out's row, Delete Account's
            // words, Start Fresh's button), placed outside that control's `.disabled`: a dialog takes
            // the enabled state of the view it hangs on, and on a wide screen it is a popover that
            // points at that view (owner, 2026-12-09: on the screen they came up at its top). One
            // state still asks them: only one is ever up (`ask(_:)`, `canAskStartFresh`). The code
            // alert stays on the screen: the system centers an alert.
            .task(id: home.wantsStartFresh) {
                guard home.wantsStartFresh else { return }
                let canStartFresh = home.setup == .keyMissing || home.setup == .tooManyDevices
                // Sign Out's or Delete Account's question is up: the list is never scrolled away
                // from under it, and the ask from outside is dropped, as it is when it finds
                // that question up later.
                if leaveQuestion.up != nil {
                    home.showStartFreshIfWanted(othersAsk: true)
                    return
                }
                // A button counted as shown may sit under the top bar or past the bottom edge (a
                // row counts as shown while it is in the list's bounds), and one the list has not
                // made yet may come only on its first layout: the least scroll brings it wholly
                // in sight (none when it is), during the wait below, so the question comes from
                // a whole button (iPhone SE at the largest text, 2026-12-10: it came over a
                // button cut at the bottom). Never from under another question.
                if canStartFresh, !home.asksStartFresh, !home.asksForEmailCode {
                    withAnimation(PassportMotion.layout(reduceMotion: reduceMotion)) { proxy.scrollTo(Self.startFreshID) }
                }
                // The sheet's own arrival first (and that scroll).
                try? await Task.sleep(for: .seconds(FixedChoices.passportStartFreshAskDelay))
                guard !Task.isCancelled else { return }
                // A leave question that came up meanwhile: dropped as above, never scrolled away
                // from under.
                if leaveQuestion.up != nil {
                    home.showStartFreshIfWanted(othersAsk: true)
                    return
                }
                // Asked from outside (the Messages list): from Start Fresh's button. When the list
                // was moved off it, it scrolls there and the question waits for the button
                // (`startFreshPending`, asked from its `onAppear`): never asked with no anchor to
                // come from, never lost on the way, never over another question.
                if !startFreshShown, canStartFresh {
                    startFreshPending = true
                    withAnimation(PassportMotion.layout(reduceMotion: reduceMotion)) { proxy.scrollTo(Self.startFreshID, anchor: .top) }
                    return
                }
                home.showStartFreshIfWanted(othersAsk: leaveQuestion.up != nil)
            }
        }
        .placeMarkScrolling(coordinator.placeMark)
        // Start Fresh's question or the code alert up: a leave question whose control left is
        // let go for good, so it never comes back beside them when its row shows again.
        .onChange(of: home.asksStartFresh || home.asksForEmailCode) { _, otherUp in
            guard otherUp, let stale = leaveQuestion.dropStale() else { return }
            if stale == .signOut { signOutAsAlert = nil } else { deleteAsAlert = nil }
        }
        .onChange(of: home.setup) { _, setup in
            if setup != .keyMissing, setup != .tooManyDevices {
                startFreshPending = false
                home.startFreshSettled()
            }
        }
        .tint(Style.ink)
        // A question at the accessibility sizes (Plain's own): nothing bright beside it.
        .environment(\.passportQuiet, questionIsUp)
        // On the screen, never on a row: the Delete Account row is disabled while it runs, and an
        // alert hung on it came up with its field and buttons dead (owner, 2026-12-09). A row
        // scrolled away would not show it at all (Start Fresh asks from the top).
        .modifier(PassportEmailCodeAlert(home: home, deviceName: deviceName))
        .onGeometryChange(for: CGFloat.self) { PassportCardMetrics.width(in: $0.size.width) } action: { cardWidth = $0 }
        .paperSheet()
        .sheetTitle(String(localized: "Passport"), onDone: onDone)
        .onChange(of: showsBack) { _, back in
            // The code is drawn when the back shows; the sheen's motion stops under it.
            if back {
                home.codeAppeared()
                tilt.stop()
            } else {
                home.codeDisappeared()
                tilt.start()
            }
        }
        .onChange(of: home.scan) { _, scan in
            if let scan { UIAccessibility.post(notification: .announcement, argument: String(localized: "@\(scan.from.handle) scanned your code.")) }
        }
        .onChange(of: home.account, initial: true) { _, account in
            if let account { leavingAccount = account }
        }
        .onChange(of: coordinator.service.profile, initial: true) { _, profile in
            if home.account != nil { leavingProfile = profile }
        }
        .onAppear { tilt.start() }
        .onDisappear {
            tilt.stop()
            if showsBack { home.codeDisappeared() }
        }
        // On showing and on coming back from the Settings app. The app's own notification: a
        // presented sheet in a hosting controller does not get a dependable `scenePhase`.
        .task { await coordinator.refreshNotifications() }
        // Notices read again on showing (at most every 30 s), so the row is current. The row
        // comes and goes on Motion.quick; under Reduce Motion the rows take their places at once
        // and the change crossfades (docs/ui-motion.md §4.4).
        .task { await coordinator.notices?.refresh() }
        .animation(reduceMotion ? nil : Motion.quick, value: coordinator.notices?.showsRow)
        .crossfadesUnderReduceMotion(coordinator.notices?.showsRow ?? false)
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            Task { await coordinator.refreshNotifications() }
        }
    }

    /// The Passport's own Notifications row, unless the privacy rows bring theirs.
    private var notificationsValue: String? {
        guard !coordinator.entries.contains(where: { $0.id == "messages.notifications" }) else { return nil }
        return PassportNotifications.rowValue(coordinator.notifications)
    }

    /// The profile on the row: while the screen leaves after a sign-out, the one it had, so the
    /// row's words never change under the fade.
    private var profile: MessagesProfile {
        home.account == nil ? (leavingProfile ?? coordinator.service.profile) : coordinator.service.profile
    }

    private var displayName: String {
        let name = profile.name
        return name.isEmpty ? ((home.account ?? leavingAccount)?.handle ?? "") : name
    }

    private var isPad: Bool { UIDevice.current.userInterfaceIdiom == .pad }

    /// Sign Out or Delete Account tapped: its confirmation, unless another question is up or one
    /// of them, or Start Fresh, is running.
    private func ask(_ confirmation: PassportLeaveConfirmation) {
        guard !home.asksStartFresh, !home.asksForEmailCode, home.leaving == nil, !home.isSettingUpAgain else { return }
        let stale = leaveQuestion.asked
        guard leaveQuestion.ask(confirmation) else { return }
        // A question taken down with its control was never answered: its form is let go too.
        if stale == .signOut { signOutAsAlert = nil } else if stale == .delete { deleteAsAlert = nil }
    }

    /// Start Fresh running holds the fresh sign-in and its code alert: no Delete Account or Sign
    /// Out meanwhile, nor while one of them runs.
    private var leavesDisabled: Bool { home.leaving != nil || home.isSettingUpAgain }

    private func confirmationBinding(_ confirmation: PassportLeaveConfirmation) -> Binding<Bool> {
        Binding(get: { leaveQuestion.asked == confirmation }, set: { if !$0 { leaveQuestion.answered(confirmation) } })
    }
    private var deviceName: String { isPad ? "iPad" : "iPhone" }

    /// The setup rows (docs/research/new-device-keys.md §3): what is happening in words a
    /// first-time person follows; Start Fresh, the one filled button, when the key is not here;
    /// or Try Again with too many devices.
    @ViewBuilder private func setupRows(_ setup: ChatSetup) -> some View {
        let service = coordinator.service
        PassportSetupStatus(setup: setup, problem: service.setupProblem)
            .accessibilityIdentifier(Self.setupIdentifier(setup))
            .listRowSeparator(setup == .keyMissing || setup == .tooManyDevices ? .hidden : .automatic, edges: .bottom)
            .task(id: setup) { if setup == .keyMissing || setup == .tooManyDevices { service.refreshJoinAvailability() } }
        // The buttons wait while setup cannot reach the server; it resumes by itself.
        let stalled = service.setupProblem != nil
        switch setup {
        case .publishing, .waitingForKey:
            EmptyView()
        case .keyMissing where service.joinAvailability != .none:
            // A scan can work (key-recovery-design §2): it is the main way; Start Fresh is the
            // plain choice under it.
            Button { coordinator.showsJoinCode = true } label: { PassportButtonLabel(title: JoinWording.useAnotherDevice) }
                .passportMainButton()
                .accessibilityIdentifier("passportUseAnotherDevice")
                .disabled(home.isSettingUpAgain || home.leaving != nil || stalled)
                .listRowSeparator(.hidden, edges: .all)
            startFreshPlain(stalled: stalled)
        case .keyMissing:
            startFreshAsking(
                Button { home.startFreshTapped(othersAsk: leaveQuestion.up != nil) } label: {
                    PassportButtonLabel(title: MessagesWording.startFresh, isBusy: home.isSettingUpAgain)
                }
                .passportMainButton()
                .accessibilityIdentifier("passportStartFresh")
                .disabled(home.isSettingUpAgain || home.leaving != nil || stalled)
            )
            .listRowSeparator(.hidden, edges: .all)
        case .tooManyDevices:
            Button { home.keepWaiting() } label: { PassportButtonLabel(title: MessagesWording.tryAgain) }
                .passportMainButton()
                .accessibilityIdentifier("passportSetupTryAgain")
                .disabled(stalled)
                .listRowSeparator(.hidden, edges: .all)
            // Start Fresh makes a one-device list, so the cap never stops it: no dead end.
            startFreshPlain(stalled: stalled)
        }
    }

    /// Start Fresh as the quiet choice under the main button.
    private func startFreshPlain(stalled: Bool) -> some View {
        startFreshAsking(
            Button { home.startFreshTapped(othersAsk: leaveQuestion.up != nil) } label: {
                HStack(spacing: Spacing.s) {
                    if home.isSettingUpAgain { ProgressView().controlSize(.small) }
                    Text(MessagesWording.startFresh)
                }
                .frame(maxWidth: .infinity, minHeight: Metrics.tapTarget)
            }
            .buttonStyle(.plain)
            // While any question is up, no color, as the main buttons (`passportQuiet`).
            .foregroundStyle(questionIsUp ? Style.inkSecondary : Style.accent)
            .animation(Motion.crossfadeAnimation, value: questionIsUp)
            .opacity(home.isSettingUpAgain || home.leaving != nil || stalled ? 0.4 : 1)
            .accessibilityIdentifier("passportStartFresh")
            .disabled(home.isSettingUpAgain || home.leaving != nil || stalled)
        )
        .listRowSeparator(.hidden, edges: .all)
    }

    /// Start Fresh's question and its scroll anchor, on whichever Start Fresh button shows (the
    /// main one, or the plain one under Use Another Device or Try Again). Outside `.disabled`,
    /// on the button that asks, as Sign Out's and Delete Account's.
    private func startFreshAsking(_ button: some View) -> some View {
        button
            .id(Self.startFreshID)
            // At the accessibility text sizes the question is taller than the room above or below
            // the button, and the system laid the popover over it, its arrow at the card: there it
            // is Plain's own question (`AccessibleQuestion`). The form is fixed when the question
            // comes up and let go when it goes.
            .accessibleQuestion(
                MessagesWording.startFreshTitle(isPad: isPad), message: MessagesWording.startFreshWarning(isPad: isPad),
                isPresented: Binding(get: { home.asksStartFresh }, set: { home.asksStartFresh = $0 }), asAlert: $startFreshAsAlert
            ) {
                Button(MessagesWording.startFresh, role: .destructive) { Task { await home.setUpAgain() } }
            }
            .onAppear {
                startFreshShown = true
                guard startFreshPending else { return }
                startFreshPending = false
                // Once the scroll that brought it has settled.
                Task {
                    try? await Task.sleep(for: .seconds(FixedChoices.passportStartFreshAskDelay))
                    // The choice went meanwhile (the key came): nothing left to ask.
                    guard home.wantsStartFresh, home.setup == .keyMissing || home.setup == .tooManyDevices else { return }
                    // Scrolled away again meanwhile: it waits for the next time it shows.
                    if startFreshShown { home.showStartFreshIfWanted(othersAsk: leaveQuestion.up != nil) } else { startFreshPending = true }
                }
            }
            .onDisappear {
                startFreshShown = false
                // Its question goes with it: never a flag left up that no dialog shows.
                if home.asksStartFresh { home.asksStartFresh = false }
                startFreshAsAlert = nil
            }
    }
    /// Start Fresh's row, for scrolling to it when it is asked from outside.
    private static let startFreshID = "passportStartFresh"

    private static func setupIdentifier(_ setup: ChatSetup) -> String {
        switch setup {
        case .publishing: "passportSetupPublishing"
        case .waitingForKey: "passportSetupWaiting"
        case .keyMissing: "passportSetupMissing"
        case .tooManyDevices: "passportSetupTooMany"
        }
    }

    /// The entries that show now: the account's sites, beside Add Friends, and the rest.
    private var sites: [PassportEntry] { shownEntries.filter { $0.id == PassportEntry.sitesID } }
    private var privacyEntries: [PassportEntry] { shownEntries.filter { $0.id != PassportEntry.sitesID } }
    private var shownEntries: [PassportEntry] { coordinator.entries.filter { $0.isShown?() ?? true } }

    private func entryRow(_ entry: PassportEntry) -> some View {
        Button { coordinator.entry = entry } label: {
            disclosing {
                LabeledContent {
                    if let value = entry.value?() { Text(value) }
                } label: { row(entry.title, entry.systemImage) }
            }
        }
        .accessibilityIdentifier("passportEntry." + entry.id)
        .placeMarkRow(entry.placeMarkID)
        .paperRows()
    }

    /// A row that opens something, with the chevron at its edge. Pushed or over the Passport, it
    /// is one drawing: the system's own chevron stood a few points off the one drawn here.
    private func disclosing(@ViewBuilder _ content: () -> some View) -> some View {
        HStack(spacing: Spacing.s) {
            content().frame(maxWidth: .infinity, alignment: .leading)
            Image(glyph: .disclosure).font(.footnote.weight(.semibold)).foregroundStyle(Color(uiColor: .tertiaryLabel))
                .accessibilityHidden(true)
        }
    }

    private func row(_ title: String, _ systemImage: String) -> some View {
        SettingsLabel(title, glyph: systemImage)
    }
}

/// An email account's fresh sign-in (docs/messages-auth.md §4A), for Delete Account and Set Up
/// on This iPhone: the code, then the action. Put it on the screen, outside anything `.disabled`:
/// an alert takes the enabled state of the view it hangs on. A code that didn't match, or not 6
/// digits, is asked again with the reason as its message; Cancel always ends the step.
struct PassportEmailCodeAlert: ViewModifier {
    var home: PassportHomeModel
    var deviceName: String

    func body(content: Content) -> some View {
        content.alert(
            LocalizedStringKey("Enter the code we just emailed you"),
            // Its buttons answer; a dismissal any other way (the Passport closing) is a Cancel.
            isPresented: Binding(get: { home.asksForEmailCode }, set: { if !$0, home.asksForEmailCode { home.answerEmailCode(nil) } })
        ) {
            TextField("6-digit code", text: Binding(get: { home.emailCodeText }, set: { home.emailCodeText = $0 }))
                .textContentType(.oneTimeCode)
                .keyboardType(.numberPad)
                .accessibilityIdentifier("passportEmailCode")
            if home.emailCodePurpose == .delete {
                Button("Delete Account", role: .destructive) { home.answerEmailCode(home.emailCodeText) }
            } else {
                Button("Continue") { home.answerEmailCode(home.emailCodeText) }
            }
            Button("Cancel", role: .cancel) { home.answerEmailCode(nil) }
        } message: {
            Text(home.emailCodeHint ?? (home.emailCodePurpose == .delete
                ? String(localized: "To delete your account, confirm it's you.") : String(localized: "To start fresh on this \(deviceName), confirm it's you.")))
        }
    }
}

/// "Leo scanned your code" under the card (share-profile §6.2, add-friends-redesign §3.4): their
/// scan sent a request, so the row answers it with Accept (or Message once friends), and ✕ puts
/// it away. No haptic: the row is the feedback, and its reader started no task.
private struct ScanRow: View {
    /// The row opens its room where it stands (what is under it moves down on the screen's
    /// spring) and its ink comes in once the room is half open; it never slides over the button
    /// under it (design review, 2026-12-07: it rose over Share My Link). Leaving, the ink goes
    /// first. Reduce Motion: a fade.
    static func arrival(reduceMotion: Bool) -> AnyTransition {
        guard !reduceMotion else { return .opacity }
        let arrive = Animation.linear(duration: Motion.suggestionFade).delay(Motion.contentSpring.duration / 2)
        return .asymmetric(insertion: .opacity.animation(arrive), removal: .opacity.animation(.linear(duration: Motion.stepFadeOut)))
    }

    var scan: PassportScan
    var home: PassportHomeModel
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: Spacing.s)) : AnyLayout(HStackLayout(spacing: Spacing.m))
        layout {
            HStack(spacing: Spacing.m) {
                PassportAvatar(photo: nil, name: scan.from.shownName, size: 44, accountID: scan.from.id)
                VStack(alignment: .leading, spacing: 2) {
                    Text(AddFriendsWording.scannedYourCode(AddFriendsWording.name(scan.from.name, handle: scan.from.handle)))
                        .font(.body)
                        .foregroundStyle(Style.ink)
                    if let line = AddFriendsWording.line(scan.from.name, handle: scan.from.handle) {
                        Text(line).font(.footnote).foregroundStyle(Style.inkSecondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .accessibilityElement(children: .combine)
            HStack(spacing: 0) {
                RowButton(title: scan.requestID != nil ? AddFriendsWording.accept : AddFriendsWording.message,
                          style: scan.requestID != nil ? .filled : .plain) {
                    let deliver = home.prepareOpenConversation?()
                    Task { await home.answerScan(preparedDelivery: deliver) }
                }
                    .accessibilityIdentifier("passportScanAdd")
                if scan.requestID != nil {
                    Button { home.dismissScan() } label: {
                        Image(systemName: "xmark").font(.footnote.weight(.semibold)).foregroundStyle(Style.inkSecondary)
                            .frame(minWidth: Metrics.tapTarget, minHeight: Metrics.tapTarget)
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(String(localized: "Not Now"))
                    .accessibilityIdentifier("passportScanNotNow")
                }
            }
        }
        .padding(.horizontal, Spacing.l)
        .padding(.vertical, Spacing.s)
        .background(Style.card, in: .rect(cornerRadius: 16, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Style.hairline, lineWidth: 1) }
        .accessibilityIdentifier("passportScanRow")
    }
}

// MARK: - My Code

/// The card's back, large, with what to do with it, who scanned it, and the two ways on: Scan
/// Their Code and Share My Link (add-friends-redesign §3.4). As tall as its content.
struct MyCodeView: View {
    @Bindable var coordinator: PassportCoordinator
    @State private var height: CGFloat = 480
    @State private var width: CGFloat = 354
    @State private var interval = Signposts.signposter.beginInterval(Signposts.passportMyCode)
    @State private var linkAnchor = PassportShareAnchor()
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: Spacing.m) {
                    PassportCardBack(code: coordinator.home.code, environment: coordinator.environment, width: width)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(String(localized: "Your code"))
                        .accessibilityIdentifier("myCodeCard")
                    Text(AddFriendsWording.myCodeHint)
                        .font(.subheadline)
                        .foregroundStyle(Style.inkSecondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(width: width)
                    if let scan = coordinator.home.scan {
                        ScanRow(scan: scan, home: coordinator.home).frame(width: width)
                            .transition(ScanRow.arrival(reduceMotion: reduceMotion))
                    }
                    VStack(spacing: Spacing.s) {
                        if PassportCamera.exists {
                            Button {
                                dismiss()
                                coordinator.scanTapped()
                            } label: { PassportButtonLabel(title: AddFriendsWording.scanTheirCode, systemImage: Glyph.scanCode.rawValue) }
                                .passportSecondButton()
                                .accessibilityIdentifier("myCodeScan")
                        }
                        Button {
                            guard let link = coordinator.home.myLink else { return }
                            linkAnchor.share(link, title: "@" + (coordinator.home.handle ?? ""), kind: "link")
                        } label: { PassportButtonLabel(title: AddFriendsWording.shareMyLink, systemImage: Glyph.share.rawValue) }
                            .passportSecondButton()
                            .background { PassportShareAnchorView(anchor: linkAnchor) }
                            .accessibilityIdentifier("myCodeShare")
                    }
                    .frame(width: width)
                }
                .padding(.vertical, Spacing.l)
                .frame(maxWidth: .infinity)
                .animation(reduceMotion ? Motion.crossfadeAnimation : Motion.content, value: coordinator.home.scan)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
            }
            .scrollBounceBehavior(.basedOnSize)
            .onGeometryChange(for: CGFloat.self) { PassportCardMetrics.width(in: $0.size.width) } action: { width = $0 }
            .paperSheet()
            .sheetTitle(String(localized: "My Code"), onDone: { dismiss() })
        }
        .presentationDetents([.height(height + 64), .large])
        .onAppear {
            coordinator.home.codeAppeared()
            Signposts.signposter.endInterval(Signposts.passportMyCode, interval)
        }
        .onDisappear { coordinator.home.codeDisappeared() }
    }
}

// MARK: - Person card

/// Where a person card opened outside the Passport's sheet goes (a commenter in Site Comments):
/// Message's conversation, and the header's ••• for the person, Report… and Block, as a
/// request's ••• has them.
struct FoundCardOutside {
    var openConversation: (String) -> Void
    /// Optional synchronous capture hook run BEFORE `model.act` awaits, returning the delivery
    /// closure invoked once a conversation id is ready (B3).
    var prepareOpenConversation: (() -> (@MainActor (String) -> Void))? = nil
    /// Report… for what the person was met through (their comment); nil leaves it out.
    var report: (() -> Void)?
    /// Block @ana; nil leaves it out.
    var block: (() -> Void)?
}

/// The person card (add-friends-redesign §3.4): a scanned code's, a link's or a commenter's
/// person, big, and one button. Add answers on the card ("Requested", then Message). No seal: a
/// scan verifies underneath, and a code that doesn't match never offers Add.
struct FoundCardView: View {
    @Bindable var model: PassportFoundModel
    /// The Passport the card is over; nil for a card opened from elsewhere (`outside`).
    var coordinator: PassportCoordinator?
    /// The scanned code's one-time number, sent back with the action (a scan only).
    var n: String?
    /// Scan Again on a code that doesn't match: back to the camera.
    var onScanAgain: (() -> Void)?
    var outside: FoundCardOutside?

    @State private var height: CGFloat = 320
    @State private var linkAnchor = PassportShareAnchor()
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: Spacing.l) {
                    VStack(spacing: Spacing.s) {
                        PassportAvatar(photo: nil, name: model.shownName, size: 72, accountID: accountID)
                        Text(model.shownName)
                            .font(.system(.title, design: .serif).weight(.semibold))
                            .foregroundStyle(Style.ink)
                            .multilineTextAlignment(.center)
                        Text(model.subtitle ?? " ")
                            .font(.subheadline)
                            .foregroundStyle(Style.inkSecondary)
                            .opacity(model.subtitle == nil ? 0 : 1)
                            .contentTransition(.opacity)
                            .animation(Motion.quick, value: model.subtitle)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("foundPerson")
                    VStack(spacing: Spacing.m) {
                        PassportLine(text: model.line)
                        controls
                    }
                    .padding(.horizontal, Spacing.xl)
                    .passportColumn()
                }
                .padding(.vertical, Spacing.l)
                .frame(maxWidth: .infinity)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
            }
            .scrollBounceBehavior(.basedOnSize)
            .paperSheet()
            .sheetTitle("", onDone: { dismiss() }) { personMenu }
        }
        .presentationDetents([.height(height + 64)])
        .onDisappear { model.dismissed() }
        .accessibilityIdentifier("foundCard")
    }

    private var accountID: String? {
        if case .found(let check) = model.phase { check.friend.id } else { nil }
    }

    @ViewBuilder private var controls: some View {
        if let title = model.actionTitle {
            Button {
                switch model.action {
                case .scanAgain?:
                    dismiss()
                    onScanAgain?()
                case .tryAgain?:
                    Task { await model.check() }
                default:
                    // Capture originating browser and ticket synchronously at the tap, BEFORE
                    // `model.act` awaits network work (B3).
                    let preparedOutside = outside?.prepareOpenConversation?()
                    let preparedCoordinator = outside == nil ? coordinator?.prepareConversationDelivery() : nil
                    Task {
                        guard let conversation = await model.act(n: n) else { return }
                        if let preparedOutside {
                            preparedOutside(conversation)
                        } else if let outside {
                            outside.openConversation(conversation)
                        } else {
                            coordinator?.open(conversation: conversation, deliver: preparedCoordinator)
                        }
                    }
                }
            } label: {
                PassportButtonLabel(title: title, isBusy: model.isActing)
            }
            .modifier(FoundButtonStyle(isMain: model.action != .message))
            .disabled(model.isActing)
            .accessibilityIdentifier("foundAction")
        } else if model.phase == .checking {
            Button {} label: { PassportButtonLabel(title: AddFriendsWording.add) }
                .passportMainButton()
                .disabled(true)
                .accessibilityLabel(AddFriendsWording.checking)
        } else if model.canRetry {
            Button(AddFriendsWording.tryAgain) { Task { await model.retry() } }
                .font(.body.weight(.semibold))
                .foregroundStyle(Style.accent)
                .frame(minHeight: Metrics.tapTarget)
                .accessibilityIdentifier("foundTryAgain")
        } else if model.offersInvite {
            Button {
                guard let coordinator, let link = coordinator.home.myLink else { return }
                linkAnchor.share(link, title: "@" + (coordinator.home.handle ?? ""), kind: "link")
            } label: {
                Label(AddFriendsWording.shareMyLink, glyph: .share).font(.body.weight(.semibold))
            }
            .foregroundStyle(Style.accent)
            .frame(minHeight: Metrics.tapTarget)
            .background { PassportShareAnchorView(anchor: linkAnchor) }
            .accessibilityIdentifier("foundInvite")
        }
    }
}

extension FoundCardView {
    /// The header's ••• on a card opened from elsewhere: Report… and Block for the person, the
    /// two a request's ••• has (Delete is the request's own). Left out once they are blocked:
    /// the card's button is Unblock then, and there is nothing to report from here.
    @ViewBuilder fileprivate var personMenu: some View {
        if let outside, outside.report != nil || outside.block != nil, model.action != .unblock, model.phase != .checking {
            Menu {
                if let report = outside.report {
                    Button { report() } label: { Label(AddFriendsWording.report, glyph: .report) }
                        .accessibilityIdentifier("foundReport")
                }
                // An account that is gone has nobody to block; its comment can still be reported.
                if let block = outside.block, model.action != nil {
                    Button(role: .destructive) { block() } label: { Label(AddFriendsWording.block(model.handle), glyph: .block) }
                        .accessibilityIdentifier("foundBlock")
                }
            } label: {
                Label(String(localized: "More"), glyph: .more).labelStyle(.iconOnly)
            }
            .menuStyle(.button)
            .buttonStyle(SheetHeaderButtonStyle(font: .body.weight(.semibold), alignment: .leading))
            .accessibilityIdentifier("foundMore")
        }
    }
}

/// The card's button: filled for the step that starts something, bordered for Message.
private struct FoundButtonStyle: ViewModifier {
    var isMain: Bool

    func body(content: Content) -> some View {
        if isMain { content.passportMainButton() } else { content.passportSecondButton() }
    }
}

#endif
