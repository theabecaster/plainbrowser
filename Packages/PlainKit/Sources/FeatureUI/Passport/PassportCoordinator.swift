#if os(iOS)
import AVFoundation
import BrowserCore
import DesignSystem
import LinkPresentation
import Messages
import Observation
import PerfSignposts
import SwiftUI
import UserNotifications

/// A row another feature puts in the Passport. The Passport shows the row and presents the
/// screen; it knows nothing else about it.
public struct PassportEntry: Identifiable {
    public let id: String
    public var title: String
    public var systemImage: String
    /// The row's value ("On", "3"), read each time the Passport shows.
    public var value: (@MainActor () -> String?)?
    /// Whether the row shows now (observable); nil: always.
    public var isShown: (@MainActor () -> Bool)?
    public var makeViewController: @MainActor () -> UIViewController

    public init(
        id: String, title: String, systemImage: String, value: (@MainActor () -> String?)? = nil,
        isShown: (@MainActor () -> Bool)? = nil, makeViewController: @escaping @MainActor () -> UIViewController
    ) {
        self.id = id
        self.title = title
        self.systemImage = systemImage
        self.value = value
        self.isShown = isShown
        self.makeViewController = makeViewController
    }
}

extension PassportEntry {
    /// The account's sites: the Passport shows this row in Add Friends' card.
    static let sitesID = "messages.sites"

    /// The row's place id: Read Receipts and Notifications are places a Plain Team card may open;
    /// the rest keep their own. The row's identity in the Passport's list too.
    var placeMarkID: String {
        switch id {
        case "messages.readReceipts": "passport.readReceipts"
        case "messages.notifications": "passport.notifications"
        default: id
        }
    }
}

enum PassportCamera {
    /// Debug's `-PlainScanFixture <code>`: the scanner runs with no camera and reads this string
    /// a moment after it opens.
    static var fixture: String? {
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: "-PlainScanFixture"), index + 1 < arguments.count else { return nil }
        return arguments[index + 1]
        #else
        return nil
        #endif
    }

    /// No back camera (an iPhone app on a Mac): the scan controls are left out.
    static var exists: Bool {
        fixture != nil || AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back) != nil
    }

    static var access: SystemAccess {
        #if DEBUG
        // `-PlainSystemAccess camera=denied`, as the site-camera tests set it.
        let arguments = ProcessInfo.processInfo.arguments
        if let index = arguments.firstIndex(of: "-PlainSystemAccess"), index + 1 < arguments.count {
            for pair in arguments[index + 1].split(separator: ",") {
                let parts = pair.split(separator: "=")
                if parts.count == 2, parts[0] == "camera", let access = SystemAccess(rawValue: String(parts[1])) { return access }
            }
        }
        if fixture != nil { return .allowed }
        #endif
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: return .allowed
        case .denied: return .denied
        case .restricted: return .restricted
        case .notDetermined: return .notDetermined
        @unknown default: return .notDetermined
        }
    }
}

/// Notifications, as the Passport shows them and as Messages asks for them: Plain's Turn On
/// card once, after a sign-up or sign-in, and iOS's question only on a Turn On. After a no,
/// the Passport has one row, "Off", that opens Plain's notification settings.
public enum PassportNotifications {
    public nonisolated enum State: Equatable, Sendable {
        case notAsked, on
        /// Allowed with alerts off: "Delivered Quietly".
        case quiet
        /// "Off": iOS was asked and the answer was no (or it was turned off in Settings).
        case off
    }

    /// Only an app (or its extension) has a notification center: in the package's own test runner
    /// (`xctest`) UserNotifications throws and ends the whole run.
    static func isAppBundle(_ url: URL) -> Bool {
        ["app", "appex"].contains(url.pathExtension)
    }

    public static func state() async -> State {
        if let debugState { return debugState }
        guard !TestIsolation.isActive, isAppBundle(Bundle.main.bundleURL) else { return .on }
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        switch settings.authorizationStatus {
        case .notDetermined: return .notAsked
        case .denied: return .off
        default: return settings.alertSetting == .enabled ? .on : .quiet
        }
    }

    /// The row's value; nil when the row is not needed. Never "On" before iOS has asked: "Not set
    /// up", and the row asks.
    public static func rowValue(_ state: State) -> String? {
        switch state {
        case .off: PassportRowWords.off
        case .quiet: String(localized: "Delivered Quietly")
        case .notAsked: String(localized: "Not set up")
        case .on: nil
        }
    }

    /// Runs once notifications are allowed: push registration. Until it is set, the system's own
    /// registration runs.
    @MainActor public static var onAuthorized: (@MainActor () -> Void)?

    /// iOS's question, once, from a Turn On. Does nothing once iOS has an answer. Returns whether
    /// they are allowed. Full alerts, never provisional.
    @MainActor
    @discardableResult
    public static func ask() async -> Bool {
        if debugState != nil { return false }
        guard !TestIsolation.isActive, UIApplication.shared.applicationState == .active else { return false }
        let center = UNUserNotificationCenter.current()
        guard await center.notificationSettings().authorizationStatus == .notDetermined else {
            return await state() != .off
        }
        var options: UNAuthorizationOptions = [.alert, .sound, .badge]
        if FixedChoices.notificationsProvisional { options.insert(.provisional) }
        let granted = (try? await center.requestAuthorization(options: options)) ?? false
        if granted {
            if let onAuthorized { onAuthorized() } else { UIApplication.shared.registerForRemoteNotifications() }
        }
        return granted
    }

    /// The way back after a no.
    @MainActor public static func openSettings() {
        guard let url = URL(string: UIApplication.openNotificationSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }
}

public enum PassportRoute: Sendable, Equatable {
    /// Its own sheet.
    case addFriends
    /// Add Friends with a username typed and looked up.
    case find(String)
    /// Notices, over the Passport's first screen. A banned account opens it over its ban notice.
    case notices
}

/// The Passport as one object: the sign-up flow, the signed-in screen, the sheets over it and
/// the links that arrive from outside. One per presented Passport.
@MainActor
@Observable
public final class PassportCoordinator {
    enum Route: Hashable { case addFriends, profile, notices }
    /// The sheet's first screen: the Passport's home, or Add Friends when a Messages control
    /// opened it.
    enum Root: Equatable { case home, addFriends }

    public let flow: PassportFlow
    public let home: PassportHomeModel
    let service: any PassportService
    let environment: PassportEnvironment
    public var entries: [PassportEntry]

    var path: [Route] = []
    var root = Root.home
    /// One per presented sheet: its rows stay as they were left while the person moves between it
    /// and the Passport.
    @ObservationIgnored private(set) lazy var addFriends = AddFriendsModel(service: service, home: home, nearby: nearby)
    var found: PassportFoundModel?
    var showsScanner = false
    var showsMyCode = false
    /// Use Another Device: the new device's code, and the old device's question after a scan.
    var showsJoinCode = false
    var joinAllow: JoinAllowSheet?
    @ObservationIgnored private var pendingJoinText: String?
    /// Scan Again was tapped: the scanner opens once the question's sheet has gone.
    @ObservationIgnored private var scansAfterJoinAllow = false
    var entry: PassportEntry?
    var toast: Toast?
    var notifications = PassportNotifications.State.on
    /// Nil where the host has no radio for it.
    public var nearby: PassportNearby?
    /// A Plain Team card's mark on the home's rows. Observed: a second card's request may replace
    /// the first on a Passport already showing.
    public var placeMark: PlaceMarkRequest?
    public var notices: NoticesCenter?

    /// A conversation to open: the host closes the Passport and shows it.
    @ObservationIgnored public var onOpenConversation: ((String) -> Void)?
    /// Captures the originating browser and side-pane ticket at the person's action, before any
    /// async work or dismissal.
    @ObservationIgnored public var prepareOpenConversation: (() -> (@MainActor (_ conversationID: String) -> Void))?
    /// Delivers a conversation with a prepared closure after dismissing the Passport.
    @ObservationIgnored var onDeliverPreparedConversation: ((_ id: String, _ deliver: @escaping @MainActor (String) -> Void) -> Void)?
    /// A web page Notices links to: the host closes the Passport and opens it in a tab. Nil
    /// leaves it to the system.
    @ObservationIgnored public var onOpenURL: ((URL) -> Void)?

    var noticesOpenURL: OpenURLAction {
        OpenURLAction { [weak self] url in
            guard let open = self?.onOpenURL else { return .systemAction }
            open(url)
            return .handled
        }
    }
    @ObservationIgnored public var onSignedUp: (() -> Void)?
    /// As `prepareOpenConversation`, when sign-up starts.
    @ObservationIgnored public var prepareSignedUp: (() -> (@MainActor () -> Void)?)?
    /// Delivers a prepared sign-up closure after dismissing the Passport.
    @ObservationIgnored var onDeliverPreparedSignedUp: ((@escaping @MainActor () -> Void) -> Void)?
    @ObservationIgnored public var onSignedIn: (() -> Void)?
    /// As `prepareOpenConversation`, when sign-in starts.
    @ObservationIgnored public var prepareSignedIn: (() -> (@MainActor () -> Void)?)?
    /// Delivers a prepared sign-in closure after dismissing the Passport.
    @ObservationIgnored var onDeliverPreparedSignedIn: ((@escaping @MainActor () -> Void) -> Void)?
    /// Report… and Block on a request, without accepting it. Nil: the request's menu leaves it out.
    @ObservationIgnored public var onReportRequest: ((FriendRequest) -> Void)?
    @ObservationIgnored public var onBlockRequest: ((FriendRequest) -> Void)?
    /// Report… and Block on someone listed under People Nearby (App Review 1.2): a stranger's
    /// name, picture and handle show there. Nil: the row's ••• leaves it out.
    @ObservationIgnored public var onReportPerson: ((Friend) -> Void)?
    @ObservationIgnored public var onBlockPerson: ((Friend) -> Void)?

    @ObservationIgnored private var pendingAdd: PassportCode?
    /// A route asked for while signed out: shown once the sign-in finishes.
    @ObservationIgnored private var pendingRoute: PassportRoute?

    public init(
        service: any PassportService, authorizer: any PassportAuthorizing, environment: PassportEnvironment = .current(),
        music: (any PassportMusic)? = nil, entries: [PassportEntry] = []
    ) {
        self.service = service
        self.environment = environment
        self.entries = entries
        flow = PassportFlow(service: service, authorizer: authorizer, environment: environment, music: music)
        home = PassportHomeModel(service: service, authorizer: authorizer, environment: environment)
        flow.prepareSignedIn = { [weak self] in self?.prepareSignedIn?() }
        flow.onDeliverPreparedSignedIn = { [weak self] deliver in
            guard let self else { return }
            // A link or Add Friends that waited for the sign-in comes first; else the host takes over.
            if !self.resumePendingAdd(), !self.resumePendingRoute() {
                if let handle = self.onDeliverPreparedSignedIn { handle(deliver) } else { deliver() }
            }
        }
        flow.prepareSignedUp = { [weak self] in self?.prepareSignedUp?() }
        flow.onDeliverPreparedSignedUp = { [weak self] deliver in
            guard let self else { return }
            if !self.resumePendingAdd(), !self.resumePendingRoute() {
                if let handle = self.onDeliverPreparedSignedUp { handle(deliver) } else { deliver() }
            }
        }
        flow.onSignedIn = { [weak self] in
            guard let self else { return }
            if !self.resumePendingAdd(), !self.resumePendingRoute() { self.onSignedIn?() }
        }
        flow.onSignedUp = { [weak self] in
            guard let self else { return }
            if !self.resumePendingAdd(), !self.resumePendingRoute() { self.onSignedUp?() }
        }
        home.prepareOpenConversation = { [weak self] in
            self?.prepareConversationDelivery() ?? { [weak self] id in self?.onOpenConversation?(id) }
        }
        home.onDeliverPreparedConversation = { [weak self] id, deliver in
            guard let self else { return }
            if let handle = self.onDeliverPreparedConversation { handle(id, deliver) } else { deliver(id) }
        }
        home.onOpenConversation = { [weak self] id in self?.onOpenConversation?(id) }
    }

    // MARK: Routes

    /// Start Fresh from outside the Passport: its home, whatever screen the Passport was on, with
    /// the confirmation up.
    public func askStartFresh() {
        root = .home
        path = []
        home.askStartFresh()
    }

    /// Use Another Device from outside the Passport: the code.
    public func showJoinCode() {
        root = .home
        path = []
        showsMyCode = false
        scansAfterJoinAllow = false
        joinAllow = nil
        showsJoinCode = true
    }

    public func scanJoinCode() {
        root = .home
        path = []
        scanTapped()
    }

    /// The scanner closes, and once it has, the question opens (it checks the code itself). Later
    /// frames of the same code do nothing.
    func scannedJoin(_ text: String) {
        guard pendingJoinText == nil, joinAllow == nil else { return }
        Signposts.signposter.emitEvent(Signposts.joinScanned)
        pendingJoinText = text
        showsScanner = false
    }

    /// The scanner went away: a code it read opens its question now (a sheet asked for while
    /// the scanner is still leaving would be dropped).
    func scannerDismissed() {
        guard let text = pendingJoinText else { return }
        pendingJoinText = nil
        joinAllow = JoinAllowSheet(phase: .checking(text))
    }

    /// Scan Again under a failed join: the question closes, then the scanner opens for the new code.
    func scanAgain() {
        guard joinAllow != nil else { return }
        scansAfterJoinAllow = true
        joinAllow = nil
    }

    /// Scan Again's scanner opens now: a cover asked for while the sheet is still leaving would
    /// be dropped.
    func joinAllowDismissed() {
        guard scansAfterJoinAllow else { return }
        scansAfterJoinAllow = false
        scanTapped()
    }

    public func open(_ route: PassportRoute) {
        if route == .notices {
            // Any session of the account, banned too; signed out there is nothing to show.
            guard notices != nil, service.account.account != nil || service.account == .banned else { return }
            Signposts.signposter.emitEvent(Signposts.passportLink, "notices")
            root = .home
            path = [.notices]
            found = nil
            showsScanner = false
            showsMyCode = false
            showsJoinCode = false
            pendingJoinText = nil
            scansAfterJoinAllow = false
            joinAllow = nil
            entry = nil
            return
        }
        guard service.account.account?.handle != nil else {
            pendingRoute = route
            return
        }
        Signposts.signposter.emitEvent(Signposts.passportLink, "addFriends")
        root = .addFriends
        path = []
        if case .find(let handle) = route {
            addFriends.setQuery(handle)
            addFriends.submit()
        }
    }

    private func resumePendingRoute() -> Bool {
        guard let route = pendingRoute else { return false }
        pendingRoute = nil
        open(route)
        return true
    }

    /// The account was banned while the Passport was up: everything over its first screen goes,
    /// so the notice and its Sign Out and Delete Account are what shows.
    func showBanNotice() {
        // Notices stays: a banned account can read them and appeal.
        path = path.filter { $0 == .notices }
        root = .home
        found = nil
        showsScanner = false
        showsMyCode = false
        entry = nil
        pendingJoinText = nil
        scansAfterJoinAllow = false
        joinAllow = nil
    }

    // MARK: Links

    /// A Passport link arrived, from anywhere. Signed in, an add link opens its found card;
    /// signed out, it waits in memory for the sign-in. An old invite link only opens the
    /// Passport.
    public func receive(_ link: PassportLink) {
        switch link {
        case .invite:
            Signposts.signposter.emitEvent(Signposts.passportLink, "join")
        case .add(let code):
            Signposts.signposter.emitEvent(Signposts.passportLink, "add")
            if service.account.account?.handle != nil {
                showFound(code, source: .link)
            } else {
                pendingAdd = code
            }
        }
    }

    private func resumePendingAdd() -> Bool {
        guard let code = pendingAdd else { return false }
        pendingAdd = nil
        showFound(code, source: .link)
        return true
    }

    func showFound(_ code: PassportCode, source: PassportFoundModel.Source) {
        let model = PassportFoundModel(code: code, source: source, service: service)
        found = model
        Task { await model.check() }
    }

    // MARK: The scanner

    /// iOS asks at this tap the first time; after a no, one line with Settings.
    func scanTapped() {
        switch PassportCamera.access {
        case .allowed, .notDetermined:
            showsScanner = true
        case .restricted:
            toast = Toast(String(localized: "Camera is restricted"))
        case .denied, .servicesOff:
            showCameraOff()
        }
    }

    func showCameraOff() {
        toast = Toast(String(localized: "Camera is off for Plain"), button: Toast.Button(FixedChoices.switchedOffToastButton)) { [weak self] in
            self?.openSettings()
        }
    }

    func openSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }

    func refreshNotifications() async {
        notifications = await PassportNotifications.state()
    }

    /// The Notifications row while iOS has not asked: its question, then the answer.
    func turnOnNotifications() async {
        await PassportNotifications.ask()
        await refreshNotifications()
        await PassportNotificationsAsk.shared.refresh()
    }

    /// The delivery captured at the person's action, before any async acceptance, lookup, or
    /// dismissal.
    public func prepareConversationDelivery() -> (@MainActor (String) -> Void)? {
        prepareOpenConversation?()
    }

    /// A found card, Add Friends, or the scanner's row led to a conversation. A `deliver`
    /// captured before async work is carried through dismissal.
    func open(conversation id: String, deliver: (@MainActor (String) -> Void)? = nil) {
        found = nil
        showsScanner = false
        showsMyCode = false
        if let deliver {
            if let onDeliverPreparedConversation {
                onDeliverPreparedConversation(id, deliver)
            } else {
                deliver(id)
            }
            return
        }
        onOpenConversation?(id)
    }
}

// MARK: - Sharing

/// One link in the share sheet, with its title and Plain's icon in the header, so the header
/// needs no fetch. The link alone: no prefilled words.
final class PassportLinkItem: NSObject, UIActivityItemSource {
    let url: URL
    let title: String

    init(url: URL, title: String) {
        self.url = url
        self.title = title
    }

    func activityViewControllerPlaceholderItem(_ controller: UIActivityViewController) -> Any { url }

    func activityViewController(_ controller: UIActivityViewController, itemForActivityType type: UIActivity.ActivityType?) -> Any? { url }

    func activityViewControllerLinkMetadata(_ controller: UIActivityViewController) -> LPLinkMetadata? {
        let metadata = LPLinkMetadata()
        metadata.originalURL = url
        metadata.url = url
        metadata.title = title
        if let icon = Bundle.main.icon { metadata.iconProvider = NSItemProvider(object: icon) }
        return metadata
    }
}

private extension Bundle {
    var icon: UIImage? {
        guard let icons = infoDictionary?["CFBundleIcons"] as? [String: Any],
              let primary = icons["CFBundlePrimaryIcon"] as? [String: Any],
              let files = primary["CFBundleIconFiles"] as? [String], let name = files.last
        else { return nil }
        return UIImage(named: name)
    }
}

/// Where a share sheet comes from: a view in the row that asked, so the sheet is a popover
/// from it on wide screens.
@MainActor
final class PassportShareAnchor {
    weak var view: UIView?

    /// Shows the share sheet for one link. `completion` gets whether something was chosen.
    func share(_ url: URL, title: String, kind: String, completion: (@MainActor (Bool) -> Void)? = nil) {
        guard present([PassportLinkItem(url: url, title: title)], completion: completion) else { return }
        Signposts.signposter.emitEvent(Signposts.passportShare, "\(kind, privacy: .public)")
    }

    /// False: it did not open.
    @discardableResult func present(_ items: [Any], completion: (@MainActor (Bool) -> Void)? = nil) -> Bool {
        // Only from the row that asked, while it is on screen in an active scene: a mint that
        // answers after the sheet closed or the app left the foreground opens nothing (the code
        // is kept, and the next tap shares it).
        guard let view, let window = view.window, window.windowScene?.activationState == .foregroundActive,
              var presenter = window.rootViewController
        else {
            completion?(false)
            return false
        }
        while let presented = presenter.presentedViewController, !presented.isBeingDismissed { presenter = presented }
        let sheet = UIActivityViewController(activityItems: items, applicationActivities: nil)
        sheet.completionWithItemsHandler = { _, completed, _, _ in
            Task { @MainActor in completion?(completed) }
        }
        sheet.popoverPresentationController?.sourceView = view
        sheet.popoverPresentationController?.sourceRect = view.bounds
        presenter.present(sheet, animated: true)
        return true
    }
}

/// Puts the anchor's view behind a row.
struct PassportShareAnchorView: UIViewRepresentable {
    let anchor: PassportShareAnchor

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        anchor.view = view
        return view
    }

    func updateUIView(_ view: UIView, context: Context) { anchor.view = view }
}

/// Share Plain: Settings > About's row. One fixed link, no account and no request.
public struct SharePlainRow: View {
    @State private var anchor = PassportShareAnchor()
    private let environment: PassportEnvironment

    public init(environment: PassportEnvironment = .current()) {
        self.environment = environment
    }

    public var body: some View {
        Button {
            anchor.share(environment.sharePlainURL, title: "Plain", kind: "plain")
        } label: {
            EdgeSymbolLabel(title: Text("Share Plain"), symbol: "square.and.arrow.up")
        }
        .tint(.primary)
        .background { PassportShareAnchorView(anchor: anchor) }
        .accessibilityIdentifier("sharePlain")
    }
}
#endif

/// Their own keys: beside a long row name a language may need its shortest words, which would
/// read wrong in the appearance menus.
enum PassportRowWords {
    static let on = String(localized: "passport.row.on", defaultValue: "On", comment: "Passport row value: the setting the row names is on. As short as the language can say it")
    static let off = String(localized: "passport.row.off", defaultValue: "Off", comment: "Passport row value: the setting the row names is off. As short as the language can say it")
}
