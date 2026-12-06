#if os(iOS)
import BrowserCore
import DesignSystem
import ImageIO
import Messages
import PerfSignposts
import PhotosUI
import SwiftUI

/// The Passport (docs/research/messages.md §7): signed out it is the offer and the sign-up;
/// signed in, the card and everything that acts on the account. It lives behind the avatar in
/// Messages, never in Settings.
public struct PassportView: View {
    @Bindable var coordinator: PassportCoordinator
    var onDone: () -> Void

    @Environment(\.horizontalSizeClass) private var sizeClass

    public init(coordinator: PassportCoordinator, onDone: @escaping () -> Void) {
        self.coordinator = coordinator
        self.onDone = onDone
    }

    public var body: some View {
        NavigationStack(path: $coordinator.path) {
            Group {
                switch coordinator.flow.stage {
                case .home:
                    PassportHomeView(coordinator: coordinator, onDone: onDone)
                case .loading:
                    Color.clear.paperSheet().sheetTitle("Passport", onDone: onDone)
                case .stopped where coordinator.flow.isBanned:
                    PassportBannedView(coordinator: coordinator, onDone: onDone)
                case .notifications:
                    PassportNotificationsPage(flow: coordinator.flow)
                default:
                    PassportSignUpView(flow: coordinator.flow, onDone: onDone)
                }
            }
            // The print hands over to the Turn On card, and the card to the Passport, in a crossfade.
            .animation(Motion.reveal, value: coordinator.flow.stage == .notifications)
            .navigationDestination(for: PassportCoordinator.Route.self) { route in
                switch route {
                case .addFriend: AddFriendView(coordinator: coordinator)
                case .profile: ProfileEditView(coordinator: coordinator)
                case .requests: RequestsView(coordinator: coordinator)
                }
            }
        }
        .tint(Style.accent)
        .overlay(alignment: .bottom) { toast }
        .sheet(item: $coordinator.found) { model in
            FoundCardView(model: model, coordinator: coordinator, n: nil)
        }
        .sheet(isPresented: $coordinator.showsMyCode) { MyCodeView(coordinator: coordinator) }
        .sheet(item: $coordinator.entry) { entry in
            PassportEntryHost(entry: entry).ignoresSafeArea()
        }
        .modifier(ScannerPresentation(coordinator: coordinator, isCompact: sizeClass == .compact))
        .onAppear {
            coordinator.flow.opened()
            coordinator.home.opened()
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

/// The scanner over the Passport: full screen in a compact width, a form sheet in a regular one
/// (share-profile §6.3).
private struct ScannerPresentation: ViewModifier {
    @Bindable var coordinator: PassportCoordinator
    var isCompact: Bool

    func body(content: Content) -> some View {
        if isCompact {
            content.fullScreenCover(isPresented: $coordinator.showsScanner) { PassportScannerView(coordinator: coordinator) }
        } else {
            content.sheet(isPresented: $coordinator.showsScanner) {
                PassportScannerView(coordinator: coordinator).presentationSizing(.form)
            }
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
/// act on. Destructive rows are last.
struct PassportHomeView: View {
    @Bindable var coordinator: PassportCoordinator
    var onDone: () -> Void

    @State private var showsBack = false
    @State private var tilt = PassportTilt()
    @State private var shareAnchor = PassportShareAnchor()
    @State private var confirmsSignOut = false
    @State private var confirmsDelete = false
    @State private var confirmsSetUp = false
    @State private var cardWidth: CGFloat = 354
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var home: PassportHomeModel { coordinator.home }

    var body: some View {
        List {
            Section {
                VStack(spacing: Spacing.m) {
                    if let account = home.account {
                        PassportCard(
                            face: PassportCardFace(account), code: home.code, environment: coordinator.environment, width: cardWidth,
                            showsBack: $showsBack, tilt: tilt
                        )
                    }
                    // My Code shows the same row while it is up: one scan, one row.
                    if let scan = home.scan, !coordinator.showsMyCode {
                        ScanRow(scan: scan, home: home).frame(width: cardWidth)
                            .transition(reduceMotion ? .opacity : .opacity.combined(with: .offset(y: 12)))
                    }
                }
                .frame(maxWidth: .infinity)
                .animation(reduceMotion ? IntroMotion.crossfade : Motion.reflow, value: home.scan)
                .listRowInsets(EdgeInsets(top: Spacing.s, leading: 0, bottom: Spacing.s, trailing: 0))
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            }

            // A phone without the account key (review B3): the wait, then the choice, in words a
            // first-time user follows. Never a silent "setting up".
            if let step = home.setupStep {
                Section {
                    setupRows(step)
                } footer: {
                    if let line = home.setUpLine { Text(line).foregroundStyle(Style.inkSecondary) }
                }
                .paperRows()
                .animation(reduceMotion ? IntroMotion.crossfade : Motion.reflow, value: step)
            }

            // The card's text is a fixed object's; at the accessibility sizes these rows say it
            // in type that grows and wraps.
            if typeSize.isAccessibilitySize, let account = home.account {
                Section {
                    LabeledContent("Handle", value: "@" + (account.handle ?? ""))
                    LabeledContent("Member Since", value: PassportCardText.memberSince(account.createdAt).replacingOccurrences(of: "Member since ", with: ""))
                    LabeledContent("Number", value: PassportCardText.number(account.memberNumber))
                }
                .paperRows()
            }

            Section {
                NavigationLink(value: PassportCoordinator.Route.profile) {
                    HStack(spacing: Spacing.m) {
                        PassportAvatar(photo: coordinator.service.profile.photoJPEG, name: displayName, size: 44)
                        VStack(alignment: .leading, spacing: Spacing.xs) {
                            Text(coordinator.service.profile.name.isEmpty ? "Name and Photo" : coordinator.service.profile.name)
                            Text("Friends see this.").font(.footnote).foregroundStyle(Style.inkSecondary)
                        }
                    }
                }
                .accessibilityIdentifier("passportProfile")
            }
            .paperRows()

            // Sharing and adding friends need this phone's keys: hidden while setup waits.
            if home.setupStep == nil { Section {
                if PassportCamera.exists {
                    Button { coordinator.scanTapped() } label: { row("Scan a Code", "qrcode.viewfinder") }
                        .accessibilityIdentifier("passportScan")
                }
                Button {
                    guard let link = home.myLink else { return }
                    shareAnchor.share(link, title: "@" + (home.handle ?? ""), kind: "link")
                } label: { row("Share My Link", "square.and.arrow.up") }
                    .background { PassportShareAnchorView(anchor: shareAnchor) }
                    .accessibilityIdentifier("passportShareLink")
                NavigationLink(value: PassportCoordinator.Route.addFriend) { row("Add a Friend", "person.badge.plus") }
                    .accessibilityIdentifier("passportAddFriend")
                if !home.incomingRequests.isEmpty {
                    NavigationLink(value: PassportCoordinator.Route.requests) {
                        LabeledContent { Text("\(home.incomingRequests.count)").monospacedDigit() } label: { row("Requests", "tray") }
                    }
                    .accessibilityIdentifier("passportRequests")
                }
            }
            .paperRows() }

            // People Nearby: one quiet row that opens in place (docs/research/nearby.md).
            if home.setupStep == nil, let nearby = coordinator.nearby {
                NearbySection(nearby: nearby, coordinator: coordinator)
            }

            if !coordinator.entries.isEmpty || notificationsValue != nil {
                Section {
                    ForEach(coordinator.entries) { entry in
                        Button { coordinator.entry = entry } label: {
                            LabeledContent {
                                HStack(spacing: Spacing.xs) {
                                    if let value = entry.value?() { Text(value) }
                                    Image(systemName: "chevron.forward").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                                }
                            } label: { row(entry.title, entry.systemImage) }
                        }
                        .accessibilityIdentifier("passportEntry." + entry.id)
                    }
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
                            LabeledContent { Text(value) } label: { row("Notifications", "bell") }
                        }
                        .accessibilityIdentifier("passportNotifications")
                    }
                }
                .paperRows()
            }

            Section {
                Button { confirmsSignOut = true } label: {
                    HStack {
                        Text("Sign Out")
                        Spacer()
                        if home.leaving == .signOut { ProgressView() }
                    }
                }
                .accessibilityIdentifier("passportSignOut")
                .confirmationDialog(home.signOutMessage(device: deviceName), isPresented: $confirmsSignOut, titleVisibility: .visible) {
                    Button("Sign Out", role: .destructive) { Task { await home.signOut() } }
                }
                Button { confirmsDelete = true } label: {
                    HStack {
                        Text("Delete Account").foregroundStyle(Style.destructive)
                        Spacer()
                        if home.leaving == .delete { ProgressView() }
                    }
                }
                .accessibilityIdentifier("passportDelete")
                .confirmationDialog(PassportHomeModel.deleteMessage, isPresented: $confirmsDelete, titleVisibility: .visible) {
                    Button("Delete Account", role: .destructive) { Task { await home.deleteAccount() } }
                }
                // An email account confirms with a fresh code (docs/messages-auth.md §4A).
                .alert("Enter the code we just emailed you", isPresented: Binding(get: { home.asksForEmailCode }, set: { if !$0 { home.answerEmailCode(nil) } })) {
                    TextField("6-digit code", text: Binding(get: { home.emailCodeText }, set: { home.emailCodeText = $0 }))
                        .textContentType(.oneTimeCode)
                        .keyboardType(.numberPad)
                    if home.emailCodePurpose == .delete {
                        Button("Delete Account", role: .destructive) { home.answerEmailCode(home.emailCodeText) }
                    } else {
                        Button("Continue") { home.answerEmailCode(home.emailCodeText) }
                    }
                    Button("Cancel", role: .cancel) { home.answerEmailCode(nil) }
                } message: {
                    Text(home.emailCodePurpose == .delete ? "To delete your account, confirm it's you." : "To set up Messages on this \(deviceName), confirm it's you.")
                }
            } footer: {
                if let line = home.leaveLine { Text(line).foregroundStyle(Style.inkSecondary) }
            }
            .paperRows()
            .disabled(home.leaving != nil)
        }
        .tint(Style.ink)
        .onGeometryChange(for: CGFloat.self) { PassportCardMetrics.width(in: $0.size.width) } action: { cardWidth = $0 }
        .paperSheet()
        .sheetTitle("Passport", onDone: onDone)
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
            if let scan { UIAccessibility.post(notification: .announcement, argument: "@\(scan.from.handle) scanned your code.") }
        }
        .nearbyLifecycle(coordinator.nearby)
        .onAppear { tilt.start() }
        .onDisappear {
            tilt.stop()
            if showsBack { home.codeDisappeared() }
        }
        // On showing and on coming back from the Settings app. The app's own notification: a
        // presented sheet in a hosting controller does not get a dependable `scenePhase`.
        .task { await coordinator.refreshNotifications() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            Task { await coordinator.refreshNotifications() }
        }
    }

    /// The Passport's own Notifications row, unless the privacy rows bring theirs.
    private var notificationsValue: String? {
        guard !coordinator.entries.contains(where: { $0.id == "messages.notifications" }) else { return nil }
        return PassportNotifications.rowValue(coordinator.notifications)
    }

    private var displayName: String {
        let name = coordinator.service.profile.name
        return name.isEmpty ? (home.handle ?? "") : name
    }

    private var deviceName: String {
        UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone"
    }

    /// The setup rows: waiting for the key, the choice when it did not come, or too many devices.
    @ViewBuilder private func setupRows(_ step: MessagesSetupStep) -> some View {
        switch step {
        case .publishing:
            EmptyView()
        case .waitingForKey:
            HStack(spacing: Spacing.m) {
                ProgressView()
                VStack(alignment: .leading, spacing: Spacing.xs) {
                    Text("Waiting for iCloud Keychain").foregroundStyle(Style.ink)
                    Text("Waiting for iCloud to bring your Messages key from your other device.").font(.footnote).foregroundStyle(Style.inkSecondary)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("passportSetupWaiting")
        case .keyMissing:
            VStack(alignment: .leading, spacing: Spacing.xs) {
                Text("Your Messages key hasn't arrived").foregroundStyle(Style.ink)
                Text("It's in iCloud Keychain on your other device. Open Plain there, or check that iCloud Keychain is on in Settings.")
                    .font(.footnote).foregroundStyle(Style.inkSecondary)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("passportSetupMissing")
            Button { home.keepWaiting() } label: { row("Check Again", "arrow.clockwise") }
                .accessibilityIdentifier("passportSetupWait")
                .disabled(home.isSettingUpAgain)
            Button { confirmsSetUp = true } label: {
                HStack {
                    row("Set Up on This \(deviceName)", "key")
                    Spacer()
                    if home.isSettingUpAgain { ProgressView() }
                }
            }
            .accessibilityIdentifier("passportSetupAgain")
            .disabled(home.isSettingUpAgain)
            .confirmationDialog("Set up Messages on this \(deviceName)?", isPresented: $confirmsSetUp, titleVisibility: .visible) {
                Button("Set Up on This \(deviceName)", role: .destructive) { Task { await home.setUpAgain() } }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Your other device will be signed out of Messages. Friends will see a notice that your Messages key changed.")
            }
        case .tooManyDevices:
            Text(PassportFailure.tooManyDevices.line ?? "").foregroundStyle(Style.ink)
                .accessibilityIdentifier("passportSetupTooMany")
            Button { home.keepWaiting() } label: { row("Try Again", "arrow.clockwise") }
        }
    }

    private func row(_ title: String, _ systemImage: String) -> some View {
        Label {
            Text(title).foregroundStyle(Style.ink)
        } icon: {
            Image(systemName: systemImage).foregroundStyle(Style.accent)
        }
    }
}

/// "@ana scanned your code." under the card (share-profile §6.2): a paper card that arrives
/// from below. No haptic: the row is the feedback, and its reader started no task.
private struct ScanRow: View {
    var scan: PassportScan
    var home: PassportHomeModel
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: Spacing.s)) : AnyLayout(HStackLayout(spacing: Spacing.m))
        layout {
            HStack(spacing: Spacing.m) {
                PassportAvatar(photo: nil, name: scan.from.shownName, size: 44, accountID: scan.from.id)
                Text("@\(scan.from.handle) scanned your code.")
                    .font(.body)
                    .foregroundStyle(Style.ink)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack(spacing: Spacing.xs) {
                if scan.requestID != nil {
                    Button("Not Now") { home.dismissScan() }
                        .frame(minWidth: Metrics.tapTarget, minHeight: Metrics.tapTarget)
                        .accessibilityIdentifier("passportScanNotNow")
                }
                Button(scan.requestID != nil ? "Add" : "Message") { Task { await home.answerScan() } }
                    .fontWeight(.semibold)
                    .frame(minWidth: Metrics.tapTarget, minHeight: Metrics.tapTarget)
                    .accessibilityIdentifier("passportScanAdd")
            }
            .buttonStyle(.plain)
            .foregroundStyle(Style.accent)
        }
        .padding(.horizontal, Spacing.l)
        .padding(.vertical, Spacing.s)
        .background(Style.card, in: .rect(cornerRadius: 16, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Style.hairline, lineWidth: 1) }
        .accessibilityIdentifier("passportScanRow")
    }
}

// MARK: - My Code

/// The card alone, back up, on a sheet as tall as its content (share-profile §6.4).
struct MyCodeView: View {
    @Bindable var coordinator: PassportCoordinator
    @State private var height: CGFloat = 360
    @State private var width: CGFloat = 354
    @State private var interval = Signposts.signposter.beginInterval(Signposts.passportMyCode)
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: Spacing.m) {
                    PassportCardBack(code: coordinator.home.code, environment: coordinator.environment, width: width)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("Your code")
                        .accessibilityIdentifier("myCodeCard")
                    if let scan = coordinator.home.scan {
                        ScanRow(scan: scan, home: coordinator.home).frame(width: width)
                            .transition(reduceMotion ? .opacity : .opacity.combined(with: .offset(y: 12)))
                    }
                }
                .padding(.vertical, Spacing.l)
                .frame(maxWidth: .infinity)
                .animation(reduceMotion ? IntroMotion.crossfade : Motion.reflow, value: coordinator.home.scan)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
            }
            .scrollBounceBehavior(.basedOnSize)
            .onGeometryChange(for: CGFloat.self) { PassportCardMetrics.width(in: $0.size.width) } action: { width = $0 }
            .paperSheet()
            .sheetTitle("My Code", onDone: { dismiss() })
        }
        .presentationDetents([.height(height + 64)])
        .onAppear {
            coordinator.home.codeAppeared()
            Signposts.signposter.endInterval(Signposts.passportMyCode, interval)
        }
        .onDisappear { coordinator.home.codeDisappeared() }
    }
}

// MARK: - Found card

/// The found card (share-profile §6.5): who the code is, the seal when the key matched, and one
/// button for the next step, or one line when there is none.
struct FoundCardView: View {
    @Bindable var model: PassportFoundModel
    var coordinator: PassportCoordinator
    /// The scanned code's one-time number, sent back with the action (a scan only).
    var n: String?

    @State private var height: CGFloat = 320
    @State private var width: CGFloat = 320
    @State private var inviteAnchor = PassportShareAnchor()
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: Spacing.l) {
                    if typeSize.isAccessibilitySize {
                        // The card is left out; the handle grows and wraps.
                        HStack(alignment: .firstTextBaseline, spacing: Spacing.s) {
                            Text("@" + model.handle).font(.system(.title, design: .serif).weight(.semibold)).foregroundStyle(Style.ink)
                            PassportSeal(size: 22).opacity(model.isVerified ? 1 : 0)
                        }
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(model.isVerified ? "@\(model.handle), verified" : "@\(model.handle)")
                    } else {
                        PassportMiniCard(handle: model.handle, isVerified: model.isVerified, width: width)
                    }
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
            .onGeometryChange(for: CGFloat.self) { min($0.size.width - 2 * Spacing.xl, 320) } action: { width = max(160, $0) }
            .paperSheet()
            .sheetTitle(model.title, onDone: { dismiss() })
        }
        .presentationDetents([.height(height + 64)])
        .onDisappear { model.dismissed() }
        .accessibilityIdentifier("foundCard")
    }

    @ViewBuilder private var controls: some View {
        if let title = model.actionTitle {
            Button {
                Task {
                    if let conversation = await model.act(n: n) { coordinator.open(conversation: conversation) }
                }
            } label: {
                PassportButtonLabel(title: title, isBusy: model.isActing)
            }
            .passportMainButton()
            .disabled(model.isActing)
            .accessibilityIdentifier("foundAction")
        } else if model.phase == .checking {
            Button {} label: { PassportButtonLabel(title: "Add") }
                .passportMainButton()
                .disabled(true)
                .accessibilityLabel("Checking")
        } else if model.canRetry {
            Button("Try Again") { Task { await model.retry() } }
                .font(.body.weight(.semibold))
                .foregroundStyle(Style.accent)
                .frame(minHeight: Metrics.tapTarget)
                .accessibilityIdentifier("foundTryAgain")
        } else if model.offersInvite {
            InviteButton(home: coordinator.home, anchor: inviteAnchor)
        }
    }
}

/// Invite a Friend as one quiet button, where a search found no one (share-plain §2).
private struct InviteButton: View {
    var home: PassportHomeModel
    var anchor: PassportShareAnchor

    var body: some View {
        Button {
            anchor.share(home.inviteLink, title: "Plain", kind: "invite")
        } label: {
            Label("Invite a Friend", systemImage: "person.badge.plus")
                .font(.body.weight(.semibold))
        }
        .foregroundStyle(Style.accent)
        .frame(minHeight: Metrics.tapTarget)
        .background { PassportShareAnchorView(anchor: anchor) }
        .accessibilityIdentifier("foundInvite")
    }
}

// MARK: - Add a Friend

/// Add a Friend (share-profile §6.6, share-plain §2): in person, one scans and the other shows,
/// so both are one tap away; then the link, the invite, and an exact handle.
struct AddFriendView: View {
    @Bindable var coordinator: PassportCoordinator
    @State private var handle = ""
    /// Return on a name that can't be one: the rule it breaks, under the field.
    @State private var problem: HandleProblem?
    @FocusState private var handleFocused: Bool
    @State private var linkAnchor = PassportShareAnchor()
    @State private var inviteAnchor = PassportShareAnchor()

    private var home: PassportHomeModel { coordinator.home }

    var body: some View {
        List {
            Section {
                HStack(spacing: Spacing.m) {
                    if PassportCamera.exists {
                        tile("Scan a Code", "qrcode.viewfinder", id: "addFriendScan") { coordinator.scanTapped() }
                    }
                    tile("My Code", "qrcode", id: "addFriendMyCode") { coordinator.showsMyCode = true }
                }
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
            }

            Section {
                HStack(spacing: 2) {
                    Text("@").foregroundStyle(Style.inkSecondary)
                    TextField("handle", text: $handle)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.asciiCapable)
                        .submitLabel(.search)
                        .focused($handleFocused)
                        .onSubmit(find)
                        .onChange(of: handle) { _, typed in
                            problem = nil
                            let normal = String(HandleRules.normalize(typed).prefix(FixedChoices.handleLength.upperBound))
                            if normal != typed { handle = normal }
                        }
                        .accessibilityLabel("Handle")
                        .accessibilityIdentifier("addFriendHandle")
                    if HandleRules.problem(handle) == nil || HandleRules.problem(handle) == .digitsOnly {
                        Button { coordinator.search(handle) } label: {
                            Image(systemName: "arrow.forward.circle.fill").font(.title2).foregroundStyle(Style.accent)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Find")
                        .accessibilityIdentifier("addFriendFind")
                        .transition(.scale(scale: 0.6).combined(with: .opacity))
                    }
                }
                .animation(Motion.quick, value: HandleRules.problem(handle) == nil)
            } footer: {
                if let problem {
                    Text(problem.line)
                        .foregroundStyle(Style.inkSecondary)
                        .accessibilityIdentifier("addFriendProblem")
                }
            }
            .paperRows()

            Section {
                Button {
                    guard let link = home.myLink else { return }
                    linkAnchor.share(link, title: "@" + (home.handle ?? ""), kind: "link")
                } label: { label("Share My Link", "square.and.arrow.up") }
                    .background { PassportShareAnchorView(anchor: linkAnchor) }
                    .accessibilityIdentifier("addFriendShareLink")
                Button {
                    inviteAnchor.share(home.inviteLink, title: "Plain", kind: "invite")
                } label: { label("Invite a Friend", "person.badge.plus") }
                    .background { PassportShareAnchorView(anchor: inviteAnchor) }
                    .accessibilityIdentifier("addFriendInvite")
            }
            .paperRows()
        }
        .tint(Style.ink)
        .paperSheet()
        .sheetTitle("Add a Friend")
    }

    /// Return: Find, when the name can be one; else the rule it breaks, keyboard still up.
    private func find() {
        switch HandleRules.searchReturn(handle) {
        case .search(let name): coordinator.search(name)
        case .explain(let rule):
            problem = rule
            Haptic.nothingThere.play()
            handleFocused = true
        case .nothing:
            handleFocused = true
        }
    }

    private func label(_ title: String, _ systemImage: String) -> some View {
        Label {
            Text(title).foregroundStyle(Style.ink)
        } icon: {
            Image(systemName: systemImage).foregroundStyle(Style.accent)
        }
    }

    /// A captioned tile, in the page sheet's tile style: a lifted card, the symbol over its word.
    private func tile(_ title: String, _ systemImage: String, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: Spacing.s) {
                Image(systemName: systemImage).font(.system(size: 28, weight: .regular)).foregroundStyle(Style.accent)
                Text(title).font(.subheadline.weight(.medium)).foregroundStyle(Style.ink).multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity, minHeight: 88)
            .padding(.vertical, Spacing.s)
            .background(Style.card, in: .rect(cornerRadius: 16, style: .continuous))
            .contentShape(.rect(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(id)
    }
}

// MARK: - Requests

/// People who wrote first (docs/research/messages-placement.md §5, "Requests"): Accept or
/// Delete, and in the row's menu Report and Block without accepting (review M17). A group invite
/// reads "Ana added you to …". Nothing here marks anything read.
struct RequestsView: View {
    @Bindable var coordinator: PassportCoordinator

    var body: some View {
        Group {
            if coordinator.home.incomingRequests.isEmpty {
                PaperEmptyState(message: "No requests.", systemImage: "tray")
            } else {
                List {
                    ForEach(coordinator.home.incomingRequests) { request in
                        RequestRow(request: request, coordinator: coordinator)
                    }
                    .paperRows()
                }
            }
        }
        .paperSheet()
        .sheetTitle("Requests")
    }
}

/// One request: who, what they sent, Delete and Accept, and a menu with Report and Block.
private struct RequestRow: View {
    let request: FriendRequest
    @Bindable var coordinator: PassportCoordinator

    private var home: PassportHomeModel { coordinator.home }
    private var work: PassportHomeModel.RequestAction? { home.requestWork[request.id] }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            HStack(alignment: .top, spacing: Spacing.m) {
                PassportAvatar(photo: nil, name: request.from.shownName, size: 40, accountID: request.from.id)
                VStack(alignment: .leading, spacing: Spacing.xs) {
                    Text(PassportRequestText.title(request)).font(.body.weight(.semibold)).foregroundStyle(Style.ink)
                    if let handleLine = PassportRequestText.handleLine(request) {
                        Text(handleLine).font(.footnote).foregroundStyle(Style.inkSecondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if coordinator.onReportRequest != nil || coordinator.onBlockRequest != nil {
                    more
                }
            }
            if let preview = request.preview, !preview.isEmpty {
                Text(preview).font(.subheadline).foregroundStyle(Style.inkSecondary).lineLimit(3)
            }
            HStack(spacing: Spacing.m) {
                Button { Task { await home.delete(request) } } label: {
                    PassportButtonLabel(title: "Delete", isBusy: work == .delete)
                }
                .passportSecondButton(role: .destructive)
                .controlSize(.regular)
                .accessibilityIdentifier("requestDelete")
                Button {
                    Task {
                        if await home.accept(request) { coordinator.open(conversation: request.id) }
                    }
                } label: {
                    PassportButtonLabel(title: "Accept", isBusy: work == .accept)
                }
                .passportMainButton()
                .controlSize(.regular)
                .accessibilityIdentifier("requestAccept")
            }
            .buttonStyle(.borderless)
            .disabled(work != nil)
            if let line = home.requestFailures[request.id] {
                Text(line)
                    .font(.footnote)
                    .foregroundStyle(Style.ink)
                    .frame(maxWidth: .infinity)
                    .multilineTextAlignment(.center)
                    .accessibilityIdentifier("requestFailure")
            }
        }
        .padding(.vertical, Spacing.xs)
        .animation(Motion.quick, value: home.requestFailures[request.id])
    }

    /// Report and Block, without accepting first (App Store 1.2).
    private var more: some View {
        Menu {
            if let report = coordinator.onReportRequest {
                Button { report(request) } label: { Label("Report…", systemImage: "flag") }
                    .accessibilityIdentifier("requestReport")
            }
            if let block = coordinator.onBlockRequest {
                Button(role: .destructive) { block(request) } label: {
                    // The glyph in the label's red: the menu's tint would make it blue.
                    Label {
                        Text("Block @\(request.from.handle)")
                    } icon: {
                        Image(uiImage: UIImage(systemName: "hand.raised")?.withTintColor(UIColor(Style.destructive), renderingMode: .alwaysOriginal) ?? UIImage())
                    }
                }
                    .accessibilityIdentifier("requestBlock")
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.body.weight(.semibold))
                .foregroundStyle(Style.inkSecondary)
                .frame(width: Metrics.tapTarget, height: Metrics.tapTarget)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .disabled(work != nil)
        .accessibilityLabel("More")
        .accessibilityIdentifier("requestMore")
    }
}

/// A request's words (review M17): a group invite names who added you and to what.
nonisolated enum PassportRequestText {
    static func title(_ request: FriendRequest) -> String {
        let who = request.from.name.flatMap { $0.isEmpty ? nil : $0 } ?? "@" + request.from.handle
        guard request.isGroup else { return who }
        if let group = request.groupTitle, !group.isEmpty { return "\(who) added you to \(group)" }
        return "\(who) added you to a group"
    }

    /// "@ana" under a name; nothing when the title already is the handle.
    static func handleLine(_ request: FriendRequest) -> String? {
        request.from.name?.isEmpty == false ? "@" + request.from.handle : nil
    }
}

// MARK: - Profile

/// The name and photo friends see (docs/messages-protocol.md §9, `profile`). Both optional; the
/// handle is who you are without them.
struct ProfileEditView: View {
    @Bindable var coordinator: PassportCoordinator
    @State private var name = ""
    @State private var photo: Data?
    @State private var picked: PhotosPickerItem?
    @State private var isLoaded = false
    @State private var photoLoad: Task<Void, Never>?
    @Environment(\.dismiss) private var dismiss

    private var profile: MessagesProfile { coordinator.service.profile }
    private var hasChanges: Bool {
        name.trimmingCharacters(in: .whitespacesAndNewlines) != profile.name || photo != profile.photoJPEG
    }

    var body: some View {
        List {
            Section {
                VStack(spacing: Spacing.m) {
                    PassportAvatar(photo: photo, name: name.isEmpty ? (coordinator.home.handle ?? "") : name, size: 96)
                    HStack(spacing: Spacing.l) {
                        // The system's picker: it runs out of process and asks for no permission.
                        // Hidden until friends receive the photo (M26): a photo only this
                        // account's own devices show would promise more than it does.
                        if FixedChoices.profilePhotoToFriends {
                            PhotosPicker(selection: $picked, matching: .images, photoLibrary: .shared()) {
                                Text(photo == nil ? "Choose Photo" : "Change Photo")
                            }
                            .accessibilityIdentifier("profileChoosePhoto")
                        }
                        if photo != nil {
                            Button("Remove") {
                                // A photo still loading must not come back after this.
                                photoLoad?.cancel()
                                picked = nil
                                photo = nil
                            }
                            .accessibilityIdentifier("profileRemovePhoto")
                        }
                    }
                    .font(.body.weight(.medium))
                    .foregroundStyle(Style.accent)
                    .buttonStyle(.plain)
                }
                .frame(maxWidth: .infinity)
                .listRowBackground(Color.clear)
            }
            Section {
                TextField("Name", text: $name)
                    .textContentType(.name)
                    // Return is Save when there is something to save; otherwise it closes the keyboard.
                    .submitLabel(.done)
                    .onSubmit { if hasChanges { save() } }
                    .onChange(of: name) { _, typed in
                        if typed.count > FixedChoices.profileNameMax { name = String(typed.prefix(FixedChoices.profileNameMax)) }
                    }
                    .accessibilityIdentifier("profileName")
            } footer: {
                if let line = coordinator.home.profileFailure?.line { Text(line).foregroundStyle(Style.inkSecondary) }
            }
            .paperRows()
        }
        .tint(Style.ink)
        .paperSheet()
        .sheetTitle("Name and Photo") {
            Button { dismiss() } label: { Label("Back", systemImage: "chevron.backward").labelStyle(.iconOnly) }
                .buttonStyle(SheetHeaderButtonStyle(font: .body.weight(.semibold), alignment: .leading))
        } trailing: {
            Button("Save", action: save)
            .buttonStyle(SheetHeaderButtonStyle(font: .headline, alignment: .trailing))
            .disabled(!hasChanges || coordinator.home.isSavingProfile)
            .accessibilityIdentifier("profileSave")
        }
        .onAppear {
            guard !isLoaded else { return }
            isLoaded = true
            name = profile.name
            photo = profile.photoJPEG
        }
        .onChange(of: picked) { _, item in
            photoLoad?.cancel()
            guard let item else { return }
            // Only the newest pick's photo is shown: an older load that finishes late is dropped.
            photoLoad = Task {
                guard let data = try? await item.loadTransferable(type: Data.self), !Task.isCancelled else { return }
                // Decoded and scaled off the main thread.
                let square = await Task.detached(priority: .userInitiated) { PassportPhoto.square(data) }.value
                guard !Task.isCancelled, let square else { return }
                photo = square
            }
        }
    }

    private func save() {
        guard !coordinator.home.isSavingProfile else { return }
        Task {
            if await coordinator.home.saveProfile(name: name, photoJPEG: photo) { dismiss() }
        }
    }
}

/// The profile photo as stored and sent: a centered square, `FixedChoices.profilePhotoSide`
/// pixels, JPEG.
nonisolated enum PassportPhoto {
    static func square(_ data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let side = FixedChoices.profilePhotoSide
        // A thumbnail big enough that the short side still covers the square after the crop.
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: side * 3,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let short = min(image.width, image.height)
        let crop = CGRect(x: (image.width - short) / 2, y: (image.height - short) / 2, width: short, height: short)
        guard let cropped = image.cropping(to: crop),
              let context = CGContext(
                  data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
              )
        else { return nil }
        context.interpolationQuality = .high
        context.draw(cropped, in: CGRect(x: 0, y: 0, width: side, height: side))
        guard let scaled = context.makeImage() else { return nil }
        let out = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(out, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, scaled, [kCGImageDestinationLossyCompressionQuality: FixedChoices.profilePhotoQuality] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? out as Data : nil
    }
}
#endif
