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
                case .home where coordinator.root == .addFriends:
                    AddFriendsView(coordinator: coordinator, onDone: onDone)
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
                case .addFriends: AddFriendsView(coordinator: coordinator)
                case .profile: ProfileEditView(coordinator: coordinator)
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
            if let setup = home.setup {
                Section {
                    setupRows(setup)
                } footer: {
                    if let line = home.setUpLine { Text(line).foregroundStyle(Style.inkSecondary) }
                }
                .paperRows()
                .animation(reduceMotion ? IntroMotion.crossfade : Motion.reflow, value: setup)
            }

            // The card's text is a fixed object's; at the accessibility sizes these rows say it
            // in type that grows and wraps.
            if typeSize.isAccessibilitySize, let account = home.account {
                Section {
                    LabeledContent("Username", value: "@" + (account.handle ?? ""))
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
                            Text(coordinator.service.profile.name.isEmpty ? ProfileEditView.title : coordinator.service.profile.name)
                            Text("Friends see this.").font(.footnote).foregroundStyle(Style.inkSecondary)
                        }
                    }
                }
                .accessibilityIdentifier("passportProfile")
            }
            .paperRows()

            // Every way to add someone is one screen (docs/research/add-friends-redesign.md); it
            // needs this phone's keys, so it waits for the setup above.
            if home.setup == nil {
                Section {
                    NavigationLink(value: PassportCoordinator.Route.addFriends) {
                        LabeledContent {
                            if !home.incomingRequests.isEmpty {
                                Text("\(home.incomingRequests.count)").monospacedDigit()
                                    .accessibilityLabel(AddFriendsWording.requestCount(home.incomingRequests.count))
                            }
                        } label: { row(AddFriendsWording.title, "person.badge.plus") }
                    }
                    .accessibilityIdentifier("passportAddFriends")
                }
                .paperRows()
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

    /// The setup rows (review B3, N4): what is happening in words a first-time person follows,
    /// then the choice when the key did not come, or Try Again with too many devices.
    @ViewBuilder private func setupRows(_ setup: ChatSetup) -> some View {
        PassportSetupStatus(setup: setup)
            .accessibilityIdentifier(Self.setupIdentifier(setup))
        switch setup {
        case .publishing, .waitingForKey:
            EmptyView()
        case .keyMissing:
            Button { home.keepWaiting() } label: { row(MessagesWording.checkAgain, "arrow.clockwise") }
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
            Button { home.keepWaiting() } label: { row(MessagesWording.tryAgain, "arrow.clockwise") }
                .accessibilityIdentifier("passportSetupTryAgain")
        }
    }

    private static func setupIdentifier(_ setup: ChatSetup) -> String {
        switch setup {
        case .publishing: "passportSetupPublishing"
        case .waitingForKey: "passportSetupWaiting"
        case .keyMissing: "passportSetupMissing"
        case .tooManyDevices: "passportSetupTooMany"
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

/// "Leo scanned your code" under the card (share-profile §6.2, add-friends-redesign §3.4): their
/// scan sent a request, so the row answers it with Accept (or Message once friends), and ✕ puts
/// it away. No haptic: the row is the feedback, and its reader started no task.
private struct ScanRow: View {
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
                          style: scan.requestID != nil ? .filled : .plain) { Task { await home.answerScan() } }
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
                            .transition(reduceMotion ? .opacity : .opacity.combined(with: .offset(y: 12)))
                    }
                    VStack(spacing: Spacing.s) {
                        if PassportCamera.exists {
                            Button {
                                dismiss()
                                coordinator.scanTapped()
                            } label: { PassportButtonLabel(title: AddFriendsWording.scanTheirCode, systemImage: "qrcode.viewfinder") }
                                .passportSecondButton()
                                .accessibilityIdentifier("myCodeScan")
                        }
                        Button {
                            guard let link = coordinator.home.myLink else { return }
                            linkAnchor.share(link, title: "@" + (coordinator.home.handle ?? ""), kind: "link")
                        } label: { PassportButtonLabel(title: AddFriendsWording.shareMyLink, systemImage: "square.and.arrow.up") }
                            .passportSecondButton()
                            .background { PassportShareAnchorView(anchor: linkAnchor) }
                            .accessibilityIdentifier("myCodeShare")
                    }
                    .frame(width: width)
                }
                .padding(.vertical, Spacing.l)
                .frame(maxWidth: .infinity)
                .animation(reduceMotion ? IntroMotion.crossfade : Motion.reflow, value: coordinator.home.scan)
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

/// The person card (add-friends-redesign §3.4): a scanned code's or a link's person, big, and one
/// button. Add answers on the card ("Requested", then Message). No seal: a scan verifies
/// underneath, and a code that doesn't match never offers Add.
struct FoundCardView: View {
    @Bindable var model: PassportFoundModel
    var coordinator: PassportCoordinator
    /// The scanned code's one-time number, sent back with the action (a scan only).
    var n: String?
    /// Scan Again on a code that doesn't match: back to the camera.
    var onScanAgain: (() -> Void)?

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
            .sheetTitle("", onDone: { dismiss() })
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
                    Task {
                        if let conversation = await model.act(n: n) { coordinator.open(conversation: conversation) }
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
                guard let link = coordinator.home.myLink else { return }
                linkAnchor.share(link, title: "@" + (coordinator.home.handle ?? ""), kind: "link")
            } label: {
                Label(AddFriendsWording.shareMyLink, systemImage: "square.and.arrow.up").font(.body.weight(.semibold))
            }
            .foregroundStyle(Style.accent)
            .frame(minHeight: Metrics.tapTarget)
            .background { PassportShareAnchorView(anchor: linkAnchor) }
            .accessibilityIdentifier("foundInvite")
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

// MARK: - Profile

/// The name and photo friends see (docs/messages-protocol.md §9, `profile`). Both optional; the
/// handle is who you are without them.
struct ProfileEditView: View {
    /// The row's and the screen's name: what can be set here (review M26: "Name and Photo" while
    /// no photo can be set).
    static var title: String { FixedChoices.profilePhotoToFriends ? "Name and Photo" : "Name" }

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
        .sheetTitle(Self.title) {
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
