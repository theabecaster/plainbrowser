#if canImport(UIKit) && DEBUG
import BrowserCore
import DesignSystem
import PerfSignposts
import UIKit
import WebEngine
import WebKit

/// One link's result in the own-page proof (docs/research/messages-proofs.md). Every time is in
/// ms from the moment the tab was asked to load the post's own page.
nonisolated struct OwnPageProofResult: Codable, Sendable {
    var url: String
    var platform: String
    var expectedKind: String
    var index: Int
    /// Whether the plan opens this platform's own page (YouTube), or this is a look at a
    /// platform that still has the post frame (TikTok): a candidate, never part of §14's pass.
    var candidate: Bool
    /// played (inline, with sound, no wall seen in the tab's addresses), played-fullscreen, wall,
    /// fallback (the page never loaded), unclassified. `played` is what the screen can tell: the
    /// sound may be an advertisement's and a prompt may be drawn over the page, so the summary
    /// passes a link only once its screenshot has been read (`read-ownpages.txt`).
    var verdict: String?
    var verdictSource: String?
    var autoVerdict = "none"
    /// The page's address once it settled (YouTube's mobile site is `m.youtube.com`).
    var finalURL: String?
    /// The page finished loading.
    var loadedMs: Double?
    var firstTapMs: Double?
    var taps = 0
    /// The first tap until WebKit reported media playing with sound; nil when it never did, or
    /// when it played before any tap.
    var tapToPlayMs: Double?
    var playing = false
    /// Playing with sound before any tap: the page's own choice in a normal tab (a tab holds
    /// only sound for a touch), recorded, not a failure.
    var playedBeforeTap = false
    var enteredFullscreen = false
    var playbackState: String?
    /// Every address the tab's page went through (a wall or a consent page shows here).
    var addresses: [String] = []
    /// The address that reads as a wall, a consent page or a way to the platform's app.
    var wall: String?
    var context: ProofContext
}

/// The own-page proof (docs/research/messages.md §4, owner decision of 2026-12-05): a platform
/// with a good mobile web player opens its own page in the child tab, with no post frame. Each
/// YouTube link of the corpus opens in a normal tab through the normal tab path (the user's own
/// protections, the tab's own web view), then the TikTok links as candidates (TikTok keeps the
/// post frame until a device run shows its page plays signed out with no wall or app prompt).
/// A small panel over the bottom of the browser shows what the screen saw and takes the verdict;
/// the page above it is the real tab. Nothing is run in the page: WebKit's playback state, the
/// tab's address and its full-screen state are all it reads.
final class OwnPageProofViewController: UIViewController, UIGestureRecognizerDelegate {
    private weak var browser: BrowserViewController?
    private let proofs: ProofsController
    private let links: [(link: ProofLink, candidate: Bool)] =
        ProofCorpus.ownPages.map { ($0, false) } + ProofCorpus.ownPageCandidates.map { ($0, true) }
    private var index = 0
    private var tabID: TabID?
    /// The last link's address, while the tab has not yet left it for the next link.
    private var stale: String?
    private var result: OwnPageProofResult?
    private var results: [Int: OwnPageProofResult] = [:]
    private var shownAt = ContinuousClock.now
    private var watch: Task<Void, Never>?
    private var tap: PassiveTap?
    private let header = UILabel()
    private let metrics = UILabel()
    private let buttons = UIStackView()

    /// The panel's height: the page shows above it.
    static let panelHeight: CGFloat = 132

    init(browser: BrowserViewController, proofs: ProofsController) {
        self.browser = browser
        self.proofs = proofs
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        Paper.apply(to: view)
        view.accessibilityIdentifier = "ownPagePanel"
        header.font = .preferredFont(forTextStyle: .footnote)
        header.textColor = Palette.ink
        header.lineBreakMode = .byTruncatingMiddle
        metrics.font = .monospacedSystemFont(ofSize: 10, weight: .regular)
        metrics.textColor = Palette.inkSecondary
        metrics.numberOfLines = 3
        metrics.accessibilityIdentifier = "ownPageMetrics"
        for (title, id, action) in [
            ("Played", "ownVerdict.played", { [weak self] in self?.record("played") } as () -> Void),
            ("Wall", "ownVerdict.wall", { [weak self] in self?.record("wall") }),
            ("Auto", "ownVerdict.auto", { [weak self] in self?.recordAuto() }),
            ("Next", "ownPageNext", { [weak self] in self?.move(by: 1) }),
            ("Close", "ownPageClose", { [weak self] in self?.close() }),
        ] {
            var configuration = UIButton.Configuration.gray()
            configuration.title = title
            configuration.cornerStyle = .capsule
            configuration.buttonSize = .small
            let button = UIButton(configuration: configuration, primaryAction: UIAction { _ in action() })
            button.accessibilityIdentifier = id
            buttons.addArrangedSubview(button)
        }
        buttons.distribution = .fillEqually
        buttons.spacing = Spacing.xs
        let stack = UIStackView(arrangedSubviews: [header, metrics, buttons])
        stack.axis = .vertical
        stack.spacing = Spacing.xs
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: Spacing.m),
            stack.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -Spacing.m),
            stack.topAnchor.constraint(equalTo: view.topAnchor, constant: Spacing.xs),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -Spacing.xs),
        ])
    }

    /// Starts the walk: called once the panel is over the browser.
    func start() {
        guard let browser, tap == nil else { return }
        // The user's own taps on the page, seen from the browser's view without taking them (the
        // tab's web view is the pool's: nothing is added to it).
        let tap = PassiveTap(target: self, action: #selector(tapped(_:)))
        browser.view.addGestureRecognizer(tap)
        self.tap = tap
        show(0)
    }

    private func ms() -> Double {
        let duration = ContinuousClock.now - shownAt
        return Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
    }

    // MARK: Walking the links

    private func show(_ next: Int) {
        guard let browser, links.indices.contains(next) else { return }
        watch?.cancel()
        index = next
        let (link, candidate) = links[next]
        header.text = "\(next + 1)/\(links.count) · \(link.platform.displayName) · own page\(candidate ? " (candidate)" : "") · \(link.url.absoluteString)"
        result = OwnPageProofResult(
            url: link.url.absoluteString, platform: link.platform.rawValue, expectedKind: link.kind.rawValue, index: next,
            candidate: candidate, verdict: results[next]?.verdict, verdictSource: results[next]?.verdictSource, context: proofs.context()
        )
        // A normal tab through the browser's own way in for a link (`openInThisWindow`); the
        // walk's next pages load in that same tab, as a link followed in it would.
        if let id = tabID, let tab = browser.session.tabs.existingTab(id) {
            // Until the tab leaves the last link's page, what it reads is that page's.
            stale = browser.session.pool.webView(for: tab)?.url?.absoluteString
            tab.load(link.url)
        } else {
            stale = nil
            browser.openInThisWindow(link.url, isPrivate: false, cause: .user)
            tabID = browser.currentTab?.id
        }
        shownAt = ContinuousClock.now
        Signposts.signposter.emitEvent(Signposts.proofOpen, "ownpage \(link.platform.rawValue)")
        browser.view.bringSubviewToFront(view)
        updateMetrics()
        // The tab's page, read four times a second: its address, its load, WebKit's playback
        // state and sound, full screen. Up to two minutes a link.
        watch = Task { [weak self] in
            for _ in 0..<480 {
                try? await Task.sleep(for: .milliseconds(250))
                guard let self, !Task.isCancelled, let browser = self.browser, let id = self.tabID,
                      let tab = browser.session.tabs.existingTab(id), let webView = browser.session.pool.webView(for: tab) else { return }
                let playback = await webView.proofPlayback()
                guard !Task.isCancelled, self.tabID == id else { return }
                self.read(webView, playback)
            }
        }
    }

    private func read(_ webView: WKWebView, _ playback: ProofPlayback) {
        guard var result else { return }
        if let stale {
            guard webView.url?.absoluteString != stale else { return }
            self.stale = nil
        }
        if let address = webView.url?.absoluteString {
            result.finalURL = address
            if result.addresses.last != address, result.addresses.count < 30 { result.addresses.append(address) }
            if result.wall == nil, Self.isWall(address, platform: result.platform) { result.wall = address }
        }
        if result.loadedMs == nil, !webView.isLoading, webView.url != nil, webView.estimatedProgress >= 1 { result.loadedMs = ms() }
        result.playbackState = playback.state
        if webView.fullscreenState == .inFullscreen || webView.fullscreenState == .enteringFullscreen {
            result.enteredFullscreen = true
            // Unattended, a full-screen player would cover the panel: recorded, then closed.
            if ProofLog.runID != nil, webView.fullscreenState == .inFullscreen { webView.closeAllMediaPresentations() }
        }
        if playback.isPlaying, !result.playing {
            result.playing = true
            if let tap = result.firstTapMs { result.tapToPlayMs = ms() - tap } else { result.playedBeforeTap = true }
        }
        self.result = result
        updateMetrics()
    }

    /// An address that is not the post's own page: a sign-in or consent page, the App Store, or
    /// another site altogether.
    static func isWall(_ address: String, platform: String) -> Bool {
        guard let url = URL(string: address), let host = url.host()?.lowercased() else { return false }
        if ["about", "blob", "data"].contains(url.scheme?.lowercased() ?? "") { return false }
        let own: [String] = switch platform {
        case SocialLink.Platform.youtube.rawValue: ["youtube.com", "youtu.be"]
        case SocialLink.Platform.tiktok.rawValue: ["tiktok.com"]
        default: []
        }
        guard own.contains(where: { host == $0 || host.hasSuffix("." + $0) }) else { return true }
        let path = url.path().lowercased()
        return host.hasPrefix("consent.") || host.hasPrefix("accounts.") || path.hasPrefix("/login") || path.hasPrefix("/signup")
    }

    @objc private func tapped(_ tap: UITapGestureRecognizer) {
        // Only taps on the page: not on the panel, and not on Plain's bars.
        let point = tap.location(in: browser?.view)
        guard let browser, result != nil, let stage = stageFrame(), browser.view.convert(stage, from: nil).contains(point),
              browser.view.hitTest(point, with: nil)?.isDescendant(of: view) != true,
              browser.presentedViewController == nil else { return }
        result?.taps += 1
        if result?.firstTapMs == nil {
            result?.firstTapMs = ms()
            Signposts.signposter.emitEvent(Signposts.proofEmbedTap)
        }
        updateMetrics()
    }

    /// The part of the page that shows, in the window: the tab's web view under Plain's top bar
    /// and above this panel.
    private func stageFrame() -> CGRect? {
        guard let browser, let id = tabID, let tab = browser.session.tabs.existingTab(id) else { return nil }
        var frame = browser.webContainer.convert(browser.webContainer.bounds, to: nil)
        let top = browser.session.pool.obscuredTop(for: tab)
        frame.origin.y += top
        frame.size.height -= top
        let panel = view.convert(view.bounds, to: nil)
        frame.size.height = min(frame.maxY, panel.minY) - frame.minY
        return frame.height > 0 ? frame : nil
    }

    private func autoVerdict() -> String {
        guard let result else { return "none" }
        if result.wall != nil { return "wall" }
        if result.playing { return result.enteredFullscreen ? "played-fullscreen" : "played" }
        if result.loadedMs == nil, ms() > 20000 { return "fallback" }
        if result.firstTapMs != nil, result.loadedMs != nil { return "unclassified" }
        return "none"
    }

    private func updateMetrics() {
        guard var result else { return }
        result.autoVerdict = autoVerdict()
        self.result = result
        func value(_ number: Double?) -> String { number.map { String(Int($0)) } ?? "-" }
        let host = result.finalURL.flatMap(URL.init(string:))?.host() ?? "-"
        metrics.text = """
        \(host) · loaded \(value(result.loadedMs)) · tap \(value(result.firstTapMs)) · tap→play \(value(result.tapToPlayMs))\(result.playedBeforeTap ? " · played untapped" : "")
        state \(result.playbackState ?? "-") · fullscreen \(result.enteredFullscreen ? "yes" : "no") · pages \(result.addresses.count)\(result.wall.map { " · WALL \($0.prefix(60))" } ?? "")
        suggested \(result.autoVerdict) · verdict \(result.verdict ?? "-")
        """
        metrics.accessibilityValue = "index=\(index);count=\(links.count);loaded=\(result.loadedMs != nil ? 1 : 0)"
            + ";tapped=\(result.firstTapMs != nil ? 1 : 0);taps=\(result.taps);playing=\(result.playing ? 1 : 0);auto=\(result.autoVerdict)"
            + ";stage=\(stageFrame().map { [$0.minX, $0.minY, $0.width, $0.height].map { String(Int($0.rounded())) }.joined(separator: ",") } ?? "")"
    }

    // MARK: Verdicts

    private func recordAuto() {
        guard result != nil else { return }
        updateMetrics()
        record(result?.autoVerdict ?? "none", source: "auto")
    }

    private func record(_ verdict: String, source: String = "lead") {
        guard result != nil else { return }
        result?.verdict = verdict
        result?.verdictSource = source
        Signposts.signposter.emitEvent(Signposts.proofVerdict, "\(verdict)")
        save()
        if index < links.count - 1 { move(by: 1) } else { updateMetrics() }
    }

    private func move(by step: Int) {
        let next = min(max(index + step, 0), links.count - 1)
        guard next != index else { return }
        save()
        show(next)
    }

    private func save() {
        guard let result else { return }
        results[index] = result
        let all = results.sorted { $0.key < $1.key }.map(\.value)
        let name = "ownpages-\(proofs.runStamp)"
        Task { [log = proofs.log] in await log.write(all, as: name) }
    }

    private func closeTab() {
        guard let browser, let id = tabID, let tab = browser.session.tabs.existingTab(id) else { return }
        tabID = nil
        browser.closeTab(tab, offer: .undoOnly)
    }

    /// Ends the walk: the proof's tab closes and the panel goes.
    func close() {
        watch?.cancel()
        watch = nil
        save()
        closeTab()
        if let tap { browser?.view.removeGestureRecognizer(tap) }
        tap = nil
        willMove(toParent: nil)
        view.removeFromSuperview()
        removeFromParent()
        proofs.ownPages = nil
    }
}
#endif
