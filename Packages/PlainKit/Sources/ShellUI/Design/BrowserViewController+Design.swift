#if canImport(UIKit) && DEBUG
import BrowserCore
import DesignSystem
import FeatureUI
import SwiftUI
import UIKit
import WebEngine

/// Design prototypes inside Plain Dev (Debug builds only; nothing of this is in Release): screens
/// built from Plain's own components on fake data, to judge a design on a real screen before its
/// feature is built. First: Site Comments (docs/research/site-comments-design.md).
///
/// - `-PlainDesign comments`: the list of states (three fingers held anywhere bring it back), and
///   a "Site Comments" row in the page sheet of every page that opens the loaded thread.
/// - `-PlainDesign comments:<state>`: that state at launch (`SiteCommentsDesignScenario`).
/// - `-PlainDesign card`: the comment card as a Messages chat shows it.
/// - `-PlainDesign row`: only the page sheet's row.
/// - `-PlainDesign safety:<screen>`: Messages' safety screens on the preview engine (`SafetyDesign`).
/// - `-PlainDesignHost <host>`: the host the row and the sheet name (default: the page's).
/// - `-PlainDesignDelay <s>`: the wait before the state shows (default 1).
/// - `-PlainDesignTintHold <s>`: how long a shared comment keeps its tint (a still capture).
/// - `-PlainDesignAfterLoad`: the wait starts once the tab on screen has loaded a page.
/// - `-PlainDesignPlay <motion>` with `-PlainDesignPlayAfter <s>` (default 2.5): runs one motion
///   on the open thread, for frame strips (`SiteCommentsDesign.play`).
enum DesignPrototypes {
    static let argument = "-PlainDesign"

    static var request: String? { value(after: argument) }
    static var isRequested: Bool { ProcessInfo.processInfo.arguments.contains(argument) }

    static func value(after argument: String) -> String? {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: argument), index + 1 < arguments.count,
              !arguments[index + 1].hasPrefix("-") else { return nil }
        return arguments[index + 1]
    }

    static func seconds(after argument: String, default fallback: TimeInterval) -> TimeInterval {
        value(after: argument).flatMap(TimeInterval.init) ?? fallback
    }
}

extension BrowserViewController {
    /// After launch has settled: shows the state asked for, or the list.
    func startDesignIfRequested() {
        guard DesignPrototypes.isRequested else { return }
        let press = UILongPressGestureRecognizer(target: self, action: #selector(designHubPressed(_:)))
        press.numberOfTouchesRequired = 3
        press.minimumPressDuration = 0.6
        press.cancelsTouchesInView = false
        view.addGestureRecognizer(press)
        let request = DesignPrototypes.request ?? "comments"
        let delay = DesignPrototypes.seconds(after: "-PlainDesignDelay", default: 1)
        let waitsForPage = ProcessInfo.processInfo.arguments.contains("-PlainDesignAfterLoad")
        Task { [weak self] in
            // Over a page: once one has loaded (a capture run types its address after launch).
            let deadline = ContinuousClock.now + .seconds(60)
            while waitsForPage, ContinuousClock.now < deadline {
                guard let self else { return }
                if let tab = self.currentTab, tab.url != nil, !tab.isLoading { break }
                try? await Task.sleep(for: .milliseconds(200))
            }
            try? await Task.sleep(for: .seconds(delay))
            guard let self else { return }
            if request == "row" {
                // Only the page sheet's row: nothing shows by itself.
            } else if request == "card" {
                self.showCommentCardDesign()
            } else if request.hasPrefix("safety:") {
                self.showSafetyDesign(String(request.dropFirst("safety:".count)))
            } else if let name = request.split(separator: ":").dropFirst().first,
                      let scenario = SiteCommentsDesignScenario(rawValue: String(name)) {
                self.showSiteCommentsDesign(scenario)
            } else {
                self.showDesignHub()
            }
        }
    }

    @objc private func designHubPressed(_ press: UILongPressGestureRecognizer) {
        guard press.state == .began else { return }
        showDesignHub()
    }

    func showDesignHub() {
        guard presentedViewController == nil else { return }
        let hub = DesignHubViewController { [weak self] choice in
            self?.dismiss(animated: true) {
                switch choice {
                case .comments(let scenario): self?.showSiteCommentsDesign(scenario)
                case .card: self?.showCommentCardDesign()
                }
            }
        }
        let navigation = UINavigationController(rootViewController: hub)
        navigation.modalPresentationStyle = .formSheet
        present(navigation, animated: true)
    }

    /// The host the prototype names: the launch argument's, else the page's without `www.`.
    private var designHost: String {
        if let host = DesignPrototypes.value(after: "-PlainDesignHost") { return host }
        return currentTab?.url?.host().map(Self.siteName) ?? SiteCommentsDesign.host
    }

    /// The page sheet's row, right after Zoom: "Site Comments" over the host, the tap that opens
    /// the thread (section 8, "Entry"). Only on a page with a host.
    ///
    /// The prototype's stand-in for `ControlRules.siteComments` (phase 1b, with `CommentHost`'s
    /// key rule): a regular tab on a loaded page with a host.
    func designSiteCommentsRow(for tab: WebEngine.Tab) -> PageSheetModel.Row? {
        guard DesignPrototypes.isRequested, !tab.isPrivate, !tab.isLoading, tab.loadError == nil,
              tab.url?.host() != nil else { return nil }
        let action = UIAction(
            title: String(localized: "Site Comments"), subtitle: designHost, image: UIImage(systemName: "text.bubble")
        ) { [weak self] _ in
            self?.showSiteCommentsDesign(.loaded)
        }
        action.accessibilityIdentifier = "menu.siteComments"
        return .action(action)
    }

    /// The Site Comments sheet in one of its states: a page sheet with medium and large detents
    /// in a compact window (large at once where the window is under 700 pt tall: the SE, the
    /// Duo's outer screen), a centered form sheet in a regular one.
    func showSiteCommentsDesign(_ scenario: SiteCommentsDesignScenario) {
        guard presentedViewController == nil else { return }
        if isEditingAddress { endAddressEditing() }
        // No field of the browser's keeps the keyboard behind the sheet.
        view.window?.endEditing(true)
        let hold = DesignPrototypes.value(after: "-PlainDesignTintHold").flatMap(Double.init).map { Duration.seconds($0) }
        let model = SiteCommentsDesign.model(for: scenario, host: designHost, tintHold: hold ?? SiteCommentsChoices.sharedTintHold)
        weak var sheet: UISheetPresentationController?
        let host = UIHostingController(rootView: SiteCommentsView(model: model) {
            // Writing wants the room: the field's focus moves a phone's sheet to large.
            sheet?.animateChanges { sheet?.selectedDetentIdentifier = .large }
        })
        host.modalPresentationStyle = .formSheet
        host.view.accessibilityIdentifier = "siteCommentsSheet"
        if let presentation = host.sheetPresentationController {
            sheet = presentation
            let height = view.window?.bounds.height ?? view.bounds.height
            Self.shape(presentation, compact: traitCollection.horizontalSizeClass == .compact)
            presentation.selectedDetentIdentifier = height < Self.designShortWindow ? .large : .medium
            // A fold, an unfold or a resize moves the sheet between its two forms.
            let registration = registerForTraitChanges([UITraitHorizontalSizeClass.self]) { (browser: BrowserViewController, _) in
                guard let sheet else { return }
                sheet.animateChanges { Self.shape(sheet, compact: browser.traitCollection.horizontalSizeClass == .compact) }
            }
            model.onClosed = { [weak self] in self?.unregisterForTraitChanges(registration) }
        }
        model.onDone = { [weak self] in self?.closeSheet() }
        model.onOpenLink = { [weak self] url in
            // The link opens in a new tab beside the page; the sheet closes as it opens.
            self?.closeSheet {
                guard let self else { return }
                self.show(self.session.tabs.newTab(url: url))
            }
        }
        // The Passport screen's stand-in: sign in or cancel, then the sheet is as it was and the
        // action that asked happens once.
        model.onNeedsPassport = { [weak host, weak model] intent in
            let passport = UIAlertController(title: "Passport (stand-in)", message: "The Passport screen opens here.", preferredStyle: .alert)
            passport.addAction(UIAlertAction(title: "Cancel", style: .cancel))
            passport.addAction(UIAlertAction(title: "Sign In", style: .default) { _ in
                model?.signedIn(as: .signedIn(handle: "robin", hasConversations: true), resuming: intent)
            })
            host?.present(passport, animated: true)
        }
        model.onSendInMessages = { [weak self] _ in
            self?.closeSheet { self?.showCommentCardDesign() }
        }
        host.presentationController?.delegate = self
        present(host, animated: true)
        if let motion = DesignPrototypes.value(after: "-PlainDesignPlay") {
            let after = DesignPrototypes.seconds(after: "-PlainDesignPlayAfter", default: 2.5)
            DispatchQueue.main.asyncAfter(deadline: .now() + after) { SiteCommentsDesign.play(motion, on: model) }
        }
    }

    /// Compact: two heights and the grabber that says so. Regular: the one centered card, as
    /// Settings and History (with a medium detent a form sheet hangs from the bottom edge).
    private static func shape(_ sheet: UISheetPresentationController, compact: Bool) {
        sheet.detents = compact ? [.medium(), .large()] : [.large()]
        sheet.prefersGrabberVisible = compact
    }

    /// Under this window height the sheet opens large: at medium the thread would be a few lines.
    private static let designShortWindow: CGFloat = 700

    func showCommentCardDesign() {
        guard presentedViewController == nil else { return }
        if isEditingAddress { endAddressEditing() }
        let host = UIHostingController(rootView: SiteCommentCardDesignView { [weak self] in self?.closeSheet() })
        host.modalPresentationStyle = .formSheet
        host.presentationController?.delegate = self
        present(host, animated: true)
    }
}

/// The prototypes' list: a Debug harness, a plain system list, as the proofs' hub.
final class DesignHubViewController: UITableViewController {
    enum Choice {
        case comments(SiteCommentsDesignScenario)
        case card
    }

    private let choose: (Choice) -> Void
    private let scenarios = SiteCommentsDesignScenario.allCases

    init(choose: @escaping (Choice) -> Void) {
        self.choose = choose
        super.init(style: .insetGrouped)
        title = "Site Comments design"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        navigationItem.rightBarButtonItem = UIBarButtonItem(systemItem: .close, primaryAction: UIAction { [weak self] _ in
            self?.dismiss(animated: true)
        })
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "row")
        tableView.accessibilityIdentifier = "designHub"
    }

    override func numberOfSections(in tableView: UITableView) -> Int { 2 }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        section == 0 ? scenarios.count : 1
    }

    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        section == 1 ? "Fake data, no network. The page sheet's Site Comments row opens the thread. Three fingers held anywhere bring this list back." : nil
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "row", for: indexPath)
        var content = cell.defaultContentConfiguration()
        content.text = indexPath.section == 0 ? scenarios[indexPath.row].title : "Comment card in Messages"
        cell.contentConfiguration = content
        cell.accessoryType = .disclosureIndicator
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        choose(indexPath.section == 0 ? .comments(scenarios[indexPath.row]) : .card)
    }
}
#endif
