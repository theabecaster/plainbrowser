#if canImport(UIKit) && DEBUG
import BrowserCore
import DesignSystem
import PerfSignposts
import UIKit
import WebEngine
import os
import WebKit

/// One link's result in the embed proof (docs/research/messages-proofs.md). Every time is in ms
/// from the moment the host page was handed to WebKit. `iframeLoadMs` and `measureMs` are
/// stand-ins for the first paint (WebKit tells no paint inside a cross-origin frame); the lead's
/// verdict is the visual check.
nonisolated struct EmbedProofResult: Codable, Sendable {
    var url: String
    var platform: String
    var expectedKind: String
    /// played (inline after one tap), shown (a photo or carousel rendered), wall, fallback; from
    /// the unattended run also played-fullscreen and unclassified (the screenshot decides).
    var verdict: String?
    /// `lead` (a tap on a verdict) or `auto` (the unattended driver took the screen's own).
    var verdictSource: String?
    var autoVerdict: String
    /// The first frame's stand-in: Instagram's `MEASURE`, else the iframe's load (WebKit tells no
    /// paint inside a cross-origin frame).
    var firstFrameMs: Double?
    var hostLoadedMs: Double?
    var iframeLoadMs: Double?
    var measureMs: Double?
    var measuredHeight: Double?
    var firstTapMs: Double?
    /// Taps on the embed: §14 asks for playing after one.
    var taps = 0
    /// The first tap, until WebKit reported media playing in the page.
    var tapToPlayMs: Double?
    var playing = false
    var enteredFullscreen = false
    var playerEvents: [String] = []
    var leftEmbed: [String] = []
    var refused: [String] = []
    var frameNavigations: [String] = []
    var processTerminated = false
    var failure: String?
    var fullSiteOpened = false
    /// The link's place in the corpus (a walk may start part way: `-PlainProofEmbedStart`).
    var index: Int? = nil
    /// WebKit's playback state when last asked after the tap (`ProofPlayback.state`): `none`
    /// means the embed holds no media at all.
    var playbackState: String? = nil
    /// The signs of Instagram's own notice in place of a video (`updateMetrics`).
    var notice: String?
    /// The first tap, until the player's own message said it plays (TikTok, YouTube). With
    /// `playing` false it is a video that runs without sound.
    var tapToPlayerPlayingMs: Double? = nil
    /// The player said it plays before any tap: Plain's rule broken (nothing plays untapped).
    var playedBeforeTap: Bool? = nil
    /// TikTok's last word on its mute (`onMute`) and volume (0 to 100).
    var playerMuted: Bool? = nil
    var playerVolume: Int? = nil
    /// The video's clock (ms) when TikTok last told it: it runs, sound or not.
    var playerClockMs: Int? = nil
    /// Whether WebKit held this embed's media for a touch (`EmbedHostPage.holdsMediaForTap`).
    var holdsMediaForTap: Bool? = nil
    /// The diagnostics probe's lines (`-PlainProofEmbedDiagnostics`), in ms of the frame's own clock.
    var diagnostics: [String]? = nil
    var context: ProofContext
}

/// The embed proof: one corpus link at a time in Plain's host page, in the pool's embed web view.
/// The lead taps play (Plain never does), watches, and taps the verdict; the screen records the
/// times and everything the embed tried. Nothing loads before its link is shown.
final class EmbedProofViewController: UIViewController, EmbedObserver {
    private weak var browser: BrowserViewController?
    private let proofs: ProofsController
    private let links = ProofCorpus.embeds
    private let slot = EmbedSlot()
    private var webView: WKWebView?
    private var result: EmbedProofResult?
    private var shownAt = ContinuousClock.now
    private var loadInterval: OSSignpostIntervalState?
    private var playInterval: OSSignpostIntervalState?
    private var playWatch: Task<Void, Never>?
    private var fullscreenObservation: NSKeyValueObservation?

    private let header = UILabel()
    private let address = UILabel()
    private let stage = UIView()
    private let standIn = UILabel()
    private let metrics = UILabel()
    private let verdicts = UIStackView()
    private let moves = UIStackView()

    init(browser: BrowserViewController, proofs: ProofsController) {
        self.browser = browser
        self.proofs = proofs
        super.init(nibName: nil, bundle: nil)
        title = "Embeds"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        Paper.apply(to: view)
        header.font = .preferredFont(forTextStyle: .headline)
        header.adjustsFontForContentSizeCategory = true
        address.font = .preferredFont(forTextStyle: .footnote)
        address.textColor = Palette.inkSecondary
        address.lineBreakMode = .byTruncatingMiddle
        metrics.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        metrics.textColor = Palette.inkSecondary
        metrics.numberOfLines = 4
        metrics.accessibilityIdentifier = "embedMetrics"
        stage.backgroundColor = .black
        stage.clipsToBounds = true
        stage.layer.cornerRadius = Radius.large
        stage.layer.cornerCurve = .continuous
        standIn.textColor = .white
        standIn.textAlignment = .center
        standIn.numberOfLines = 0
        standIn.font = .preferredFont(forTextStyle: .subheadline)
        standIn.translatesAutoresizingMaskIntoConstraints = false
        stage.addSubview(standIn)

        for (title, verdict) in [("Played", "played"), ("Shown", "shown"), ("Wall", "wall"), ("Fallback", "fallback")] {
            verdicts.addArrangedSubview(button(title, id: "verdict.\(verdict)") { [weak self] in self?.record(verdict) })
        }
        // The unattended driver's verdict: the screen's own, at the moment it is taken.
        verdicts.addArrangedSubview(button("Auto", id: "verdict.auto") { [weak self] in self?.recordAuto() })
        verdicts.distribution = .fillEqually
        verdicts.spacing = Spacing.s
        moves.addArrangedSubview(button("Previous", id: "embedPrevious") { [weak self] in self?.move(by: -1) })
        moves.addArrangedSubview(button("Full site", id: "embedFullSite") { [weak self] in self?.openFullSite() })
        moves.addArrangedSubview(button("Next", id: "embedNext") { [weak self] in self?.move(by: 1) })
        moves.distribution = .fillEqually
        moves.spacing = Spacing.s

        let stack = UIStackView(arrangedSubviews: [header, address, stage, metrics, verdicts, moves])
        stack.axis = .vertical
        stack.spacing = Spacing.s
        stack.setCustomSpacing(Spacing.m, after: metrics)
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: Spacing.l),
            stack.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -Spacing.l),
            stack.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: Spacing.s),
            stack.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -Spacing.s),
            standIn.leadingAnchor.constraint(equalTo: stage.leadingAnchor, constant: Spacing.l),
            standIn.trailingAnchor.constraint(equalTo: stage.trailingAnchor, constant: -Spacing.l),
            standIn.centerYAnchor.constraint(equalTo: stage.centerYAnchor),
        ])
        show(min(proofs.embedIndex, links.count - 1))
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        // The stage's place, for the unattended driver's tap.
        updateMetrics()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        // Off screen, the embed goes (no web view left behind).
        guard isMovingFromParent || navigationController?.isBeingDismissed == true else { return }
        save()
        tearDown()
    }

    private func button(_ title: String, id: String, action: @escaping () -> Void) -> UIButton {
        var configuration = UIButton.Configuration.gray()
        configuration.title = title
        configuration.cornerStyle = .capsule
        let button = UIButton(configuration: configuration, primaryAction: UIAction { _ in action() })
        button.accessibilityIdentifier = id
        return button
    }

    // MARK: Walking the corpus

    private func show(_ index: Int) {
        tearDown()
        guard let browser, links.indices.contains(index) else { return }
        proofs.embedIndex = index
        let link = links[index]
        header.text = "\(index + 1)/\(links.count) · \(link.platform.displayName) · \(link.kind.rawValue)"
        address.text = link.url.absoluteString
        standIn.text = "\(link.platform.displayName) \(link.kind.rawValue)\nLoading…"
        standIn.isHidden = false
        // Every look at a link measures afresh; only an earlier verdict stays until changed.
        result = EmbedProofResult(
            url: link.url.absoluteString, platform: link.platform.rawValue, expectedKind: link.kind.rawValue,
            verdict: proofs.embedResults[index]?.verdict, verdictSource: proofs.embedResults[index]?.verdictSource,
            autoVerdict: "none", index: index, context: proofs.context()
        )
        // X stays out of the proofs' walk, as measured (its embed is checked in the post frame).
        guard let social = SocialLink(link.url), social.platform != .x else {
            result?.failure = "not an embeddable link"
            updateMetrics()
            return
        }
        var page = EmbedHostPage(social)
        // A look at the other media rule (the TikTok variants driver): `tap` has WebKit hold the
        // media for a touch, `free` does not.
        if social.platform == .tiktok, let rule = ProofsController.value(after: "-PlainProofTikTokMedia") {
            page.holdsMediaForTap = rule == "tap"
        }
        result?.holdsMediaForTap = page.holdsMediaForTap
        let diagnostics = ProcessInfo.processInfo.arguments.contains("-PlainProofEmbedDiagnostics")
        if diagnostics { result?.diagnostics = [] }
        stage.backgroundColor = link.expectsVideo ? .black : Palette.paperCard
        shownAt = ContinuousClock.now
        loadInterval = Signposts.signposter.beginInterval(Signposts.proofEmbedLoad, id: Signposts.signposter.makeSignpostID(), "\(link.platform.rawValue)")
        let webView = browser.session.pool.embedWebView(for: page, dark: link.expectsVideo, in: slot, observer: self, diagnostics: diagnostics)
        webView.translatesAutoresizingMaskIntoConstraints = false
        stage.insertSubview(webView, belowSubview: standIn)
        NSLayoutConstraint.activate([
            webView.leadingAnchor.constraint(equalTo: stage.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: stage.trailingAnchor),
            webView.topAnchor.constraint(equalTo: stage.topAnchor),
            webView.bottomAnchor.constraint(equalTo: stage.bottomAnchor),
        ])
        // The lead's own taps, seen without taking them from the embed.
        let tap = PassiveTap(target: self, action: #selector(tapped))
        webView.addGestureRecognizer(tap)
        fullscreenObservation = webView.observe(\.fullscreenState, options: [.new]) { [weak self] webView, _ in
            MainActor.assumeIsolated {
                if webView.fullscreenState == .inFullscreen || webView.fullscreenState == .enteringFullscreen {
                    self?.result?.enteredFullscreen = true
                    self?.updateMetrics()
                }
                // Unattended, a full-screen player would cover the verdicts: it is recorded above,
                // then closed so the run goes on.
                if ProofLog.runID != nil, webView.fullscreenState == .inFullscreen {
                    webView.closeAllMediaPresentations()
                }
            }
        }
        self.webView = webView
        updateMetrics()
    }

    private func tearDown() {
        playWatch?.cancel()
        playWatch = nil
        fullscreenObservation = nil
        if let loadInterval { Signposts.signposter.endInterval(Signposts.proofEmbedLoad, loadInterval, "abandoned") }
        loadInterval = nil
        if let playInterval { Signposts.signposter.endInterval(Signposts.proofEmbedPlay, playInterval, "abandoned") }
        playInterval = nil
        browser?.session.pool.releaseEmbedWebView(in: slot)
        webView = nil
    }

    private func move(by step: Int) {
        let next = min(max(proofs.embedIndex + step, 0), links.count - 1)
        guard next != proofs.embedIndex || webView == nil else { return }
        // What this link measured is kept even without a verdict.
        save()
        show(next)
    }

    private func recordAuto() {
        guard result != nil else { return }
        updateMetrics()
        record(result?.autoVerdict ?? "none", source: "auto")
    }

    private func record(_ verdict: String, source: String = "lead") {
        guard var result else { return }
        result.verdict = verdict
        result.verdictSource = source
        self.result = result
        Signposts.signposter.emitEvent(Signposts.proofVerdict, "\(verdict)")
        Haptic.selection.play(in: view)
        save()
        if proofs.embedIndex < links.count - 1 { move(by: 1) } else { updateMetrics() }
    }

    /// The full site, as the post frame's "Open on <platform>" does: a normal tab with the user's
    /// own protections. The hub comes back with three fingers.
    private func openFullSite() {
        guard let browser, let link = links[safe: proofs.embedIndex] else { return }
        result?.fullSiteOpened = true
        save()
        tearDown()
        let ticket = browser.sidePaneUI.ticket()
        navigationController?.dismiss(animated: true) {
            browser.openInThisWindow(link.url, isPrivate: false, cause: .late(ticket, door: "embedProof.fullSite"))
        }
    }

    private func save() {
        guard let result else { return }
        proofs.embedResults[proofs.embedIndex] = result
        let all = proofs.embedResults.sorted { $0.key < $1.key }.map(\.value)
        // A look at one platform's variants is not the corpus walk: its own file.
        let variant = ProofsController.value(after: "-PlainProofTikTokMedia")
        let name = variant.map { "embedvariant-\($0)-\(proofs.runStamp)" } ?? "embeds-\(proofs.runStamp)"
        Task { [log = proofs.log] in await log.write(all, as: name) }
    }

    private func ms() -> Double {
        let duration = ContinuousClock.now - shownAt
        return Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
    }

    // MARK: What happens in the embed

    @objc private func tapped() {
        result?.taps += 1
        guard result?.firstTapMs == nil, let webView else { return updateMetrics() }
        result?.firstTapMs = ms()
        Signposts.signposter.emitEvent(Signposts.proofEmbedTap)
        playInterval = Signposts.signposter.beginInterval(Signposts.proofEmbedPlay)
        let tapAt = ContinuousClock.now
        // Watches WebKit's own playback state (every frame's media: not paused, and making sound;
        // `ProofPlayback`), up to 40 s: past the driver's second tap and its waits.
        playWatch = Task { [weak self, weak webView] in
            for _ in 0..<400 {
                try? await Task.sleep(for: .milliseconds(100))
                guard let self, let webView, !Task.isCancelled else { return }
                let playback = await webView.proofPlayback()
                // Another link may be on screen by now: its result is not this one's.
                guard !Task.isCancelled, webView === self.webView else { return }
                result?.playbackState = playback.state
                if playback.isPlaying {
                    let duration = ContinuousClock.now - tapAt
                    result?.tapToPlayMs = Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
                    result?.playing = true
                    if let playInterval { Signposts.signposter.endInterval(Signposts.proofEmbedPlay, playInterval) }
                    playInterval = nil
                    updateMetrics()
                    return
                }
            }
        }
        updateMetrics()
    }

    func embed(_ slot: EmbedSlot, did event: EmbedEvent) {
        guard slot == self.slot, result != nil else { return }
        switch event {
        case .hostLoaded:
            result?.hostLoadedMs = ms()
        case .message(let message):
            switch message {
            case .frameLoad:
                if result?.iframeLoadMs == nil { result?.iframeLoadMs = ms() }
                if result?.firstFrameMs == nil, result?.platform != SocialLink.Platform.instagram.rawValue {
                    let loaded = result?.iframeLoadMs
                    result?.firstFrameMs = loaded
                }
                standIn.isHidden = true
                if let loadInterval { Signposts.signposter.endInterval(Signposts.proofEmbedLoad, loadInterval) }
                loadInterval = nil
            case .measure(let height, _):
                if result?.measureMs == nil {
                    let measured = ms()
                    result?.measureMs = measured
                    result?.firstFrameMs = measured
                }
                result?.measuredHeight = height
            case .player(_, let event, let value, _):
                switch event {
                case .mute:
                    result?.playerMuted = value == 1
                case .volume:
                    result?.playerVolume = value
                case .clock:
                    // Once a second: kept as the last value, not as a line each.
                    result?.playerClockMs = value
                    return
                case .stateChange where value == 1:
                    if let tap = result?.firstTapMs {
                        if result?.tapToPlayerPlayingMs == nil { result?.tapToPlayerPlayingMs = ms() - tap }
                    } else {
                        result?.playedBeforeTap = true
                    }
                case .ready, .stateChange, .error, .playerError:
                    break
                }
                if (result?.playerEvents.count ?? 0) < 60 {
                    result?.playerEvents.append("\(Int(ms())) \(event.rawValue) \(value.map(String.init) ?? "-")")
                }
            }
        case .leftEmbed(let url, let tapped):
            result?.leftEmbed.append("\(tapped ? "tap" : "auto") \(url?.absoluteString ?? "-")")
        case .refusedScheme(let url):
            result?.refused.append("scheme \(url?.absoluteString ?? "-")")
        case .refusedWindow(let url):
            result?.refused.append("window \(url?.absoluteString ?? "-")")
        case .frameNavigation(let url):
            if (result?.frameNavigations.count ?? 0) < 30 { result?.frameNavigations.append(url.absoluteString) }
        case .processTerminated:
            result?.processTerminated = true
            standIn.text = "The embed stopped.\nPrevious / Next reloads it."
            standIn.isHidden = false
        case .probe(let line):
            if (result?.diagnostics?.count ?? 0) < 160 { result?.diagnostics?.append("\(Int(ms())) \(line)") }
            return
        case .evicted:
            webView = nil
        case .failed(let message):
            result?.failure = message
        }
        updateMetrics()
    }

    /// What the screen saw, with no script in the embed: WebKit's playback state for the whole
    /// page, the host page's own messages (`MEASURE`, player errors) and the frame's navigations.
    /// A suggestion for the lead; the unattended run records it (`recordAuto`). What it cannot
    /// tell apart without looking (a video that loaded but did not play: a wall drawn inside the
    /// frame, the platform's own label, or a slow start) is `unclassified`, and the run's
    /// screenshot of the link decides.
    private func autoVerdict() -> String {
        guard let result else { return "none" }
        let expectsVideo = links[safe: proofs.embedIndex]?.expectsVideo ?? false
        let walls = ["/accounts/login", "/challenge", "/login", "consent."]
        if result.frameNavigations.dropFirst().contains(where: { url in walls.contains { url.contains($0) } }) { return "wall" }
        // Nothing plays before the user's tap: a player that says otherwise fails the link.
        if result.playedBeforeTap == true { return "autoplayed" }
        // An embed that ended (its process) or failed is no pass, whatever played before.
        let playerFailed = result.playerEvents.contains { $0.contains(" \(EmbedMessage.PlayerEvent.error.rawValue) ") || $0.contains(" \(EmbedMessage.PlayerEvent.playerError.rawValue) ") }
        if result.failure != nil || result.processTerminated || playerFailed { return "fallback" }
        if result.playing { return result.enteredFullscreen ? "played-fullscreen" : "played" }
        if result.measuredHeight != nil, !expectsVideo { return "shown" }
        // Instagram's embed of a post it will not show (deleted, private, age-gated, embedding
        // off) loads but never sends its height.
        if result.platform == SocialLink.Platform.instagram.rawValue, result.iframeLoadMs != nil, result.measuredHeight == nil,
           ms() - (result.iframeLoadMs ?? 0) > 3000 { return "fallback" }
        // Nothing came in 15 s: the card stays (Plain's fallback for an embed that never loads).
        if result.iframeLoadMs == nil, ms() > 15000 { return "fallback" }
        // The player says it plays and WebKit hears no sound: a video running silent (the Duo's
        // TikTok embeds, 2026-12-05). Not a pass: a person would hear nothing.
        if result.tapToPlayerPlayingMs != nil { return "played-silent" }
        if expectsVideo, result.firstTapMs != nil, result.iframeLoadMs != nil { return "unclassified" }
        return "none"
    }

    /// Whether each tap on this Instagram embed asked to open the post itself on Instagram (a new
    /// window or a link out to the post's own address) and nothing else left the embed.
    private func asksForOwnPost(_ result: EmbedProofResult) -> Bool {
        guard result.platform == SocialLink.Platform.instagram.rawValue, let link = URL(string: result.url) else { return false }
        let exits = result.leftEmbed.filter { $0.hasPrefix("tap ") }.map { String($0.dropFirst(4)) }
            + result.refused.filter { $0.hasPrefix("window ") }.map { String($0.dropFirst(7)) }
        guard !exits.isEmpty, exits.count >= result.taps, result.leftEmbed.count + result.refused.count == exits.count else { return false }
        return exits.allSatisfy { exit in
            guard let url = URL(string: exit), let host = url.host()?.lowercased() else { return false }
            return (host == "instagram.com" || host.hasSuffix(".instagram.com")) && url.path().hasPrefix(link.path())
        }
    }

    private func updateMetrics() {
        guard var result else { return }
        result.autoVerdict = autoVerdict()
        // What Instagram's own notice in place of a video looks like from here: the post shows (it
        // sent its height), the embed holds no media at all (WebKit's state is `none`) and every
        // tap asks for the post's own page on Instagram. A player that never came up reads the
        // same, so the verdict stays unclassified: the summary counts the link as shown only
        // once that run's screenshot has been read (the run's `read-notices.txt`, proofs-summary.py).
        let expectsVideo = links[safe: proofs.embedIndex]?.expectsVideo ?? false
        result.notice = expectsVideo && result.autoVerdict == "unclassified" && result.measuredHeight != nil
            && result.playbackState == "none" && asksForOwnPost(result)
            ? "no player in the embed; every tap opens the post on Instagram" : nil
        self.result = result
        func value(_ number: Double?) -> String { number.map { String(Int($0)) } ?? "-" }
        metrics.text = """
        host \(value(result.hostLoadedMs)) · iframe \(value(result.iframeLoadMs)) · measure \(value(result.measureMs)) (\(value(result.measuredHeight)) pt)
        tap \(value(result.firstTapMs)) · tap→play \(value(result.tapToPlayMs)) · player \(value(result.tapToPlayerPlayingMs))\(result.playerMuted == true ? " muted" : "") · fullscreen \(result.enteredFullscreen ? "yes" : "no")
        out \(result.leftEmbed.count) · refused \(result.refused.count) · frames \(result.frameNavigations.count)\(result.processTerminated ? " · ENDED" : "")
        suggested \(result.autoVerdict) · verdict \(result.verdict ?? "-")\(result.failure.map { " · \($0)" } ?? "")
        """
        // For the unattended driver: the same, in one line it can parse.
        metrics.accessibilityValue = "index=\(proofs.embedIndex);count=\(links.count);video=\(links[safe: proofs.embedIndex]?.expectsVideo ?? false ? 1 : 0)"
            + ";loaded=\(result.iframeLoadMs != nil || result.failure != nil ? 1 : 0);measured=\(result.measuredHeight != nil ? 1 : 0)"
            + ";tapped=\(result.firstTapMs != nil ? 1 : 0);taps=\(result.taps);playing=\(result.playing ? 1 : 0);auto=\(result.autoVerdict)"
            + ";player=\(result.tapToPlayerPlayingMs != nil ? 1 : 0)"
            + ";stage=\(stage.proofFrame)"
    }
}

/// Sees a tap without taking it: the embed gets every touch as if nothing watched.
final class PassiveTap: UITapGestureRecognizer, UIGestureRecognizerDelegate {
    override init(target: Any?, action: Selector?) {
        super.init(target: target, action: action)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
        delegate = self
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        true
    }
}
/// What WebKit says of an embed's media, with no script in it.
nonisolated struct ProofPlayback: Sendable {
    /// WebKit's public state: `none`, `playing`, `paused` or `suspended`. `playing` alone proves
    /// nothing: WebKit says it for any page whose media is not paused, so also for a video that
    /// has not started yet (measured on the Duo simulator: both of the memory proof's embeds
    /// read `playing` two seconds after loading, before any tap).
    var state: String
    /// The page is making sound now (WebKit's `_isPlayingAudio`, Debug only like the proofs);
    /// nil when WebKit has no such property.
    var audio: Bool?

    /// Media is really playing: not paused, and the page makes sound. Without the sound signal
    /// nothing counts as playing (the public state alone is the false positive above): the link
    /// stays unclassified and its screenshot decides.
    var isPlaying: Bool { state == "playing" && audio == true }
}

extension WKWebView {
    func proofPlayback() async -> ProofPlayback {
        let state: String
        switch await requestMediaPlaybackState() {
        case .none: state = "none"
        case .playing: state = "playing"
        case .paused: state = "paused"
        case .suspended: state = "suspended"
        @unknown default: state = "unknown"
        }
        let audio = responds(to: NSSelectorFromString("_isPlayingAudio")) ? value(forKey: "_isPlayingAudio") as? Bool : nil
        return ProofPlayback(state: state, audio: audio)
    }
}

extension UIView {
    /// `x,y,w,h` in the window, for the unattended drivers' taps (in a proof screen's state).
    var proofFrame: String {
        let frame = convert(bounds, to: nil)
        return [frame.minX, frame.minY, frame.width, frame.height].map { String(Int($0.rounded())) }.joined(separator: ",")
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
#endif
