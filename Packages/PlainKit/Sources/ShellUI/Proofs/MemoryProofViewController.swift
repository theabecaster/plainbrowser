#if canImport(UIKit) && DEBUG
import BrowserCore
import Darwin
import DesignSystem
import PerfSignposts
import UIKit
import WebEngine
import os
import WebKit

/// The memory proof's summary file.
nonisolated struct MemoryProofSummary: Codable, Sendable {
    var tabsOpened: Int
    var seconds: Int
    /// Seconds both embeds played at once. WebKit lets one page at a time make sound: starting the
    /// second embed pauses the first, so this stays near zero and is not a pass condition.
    var bothPlayingSeconds: Int
    /// Seconds with both embeds live (each with its web content process) and at least one playing:
    /// what a conversation's paging holds (the embed on screen and the next).
    var liveSeconds: Int? = nil
    var peakFootprintMB: Double
    var minAvailableMB: Double
    var kills: [String]
    var recoveries: [String]
    /// The embeds (0 YouTube, 1 Instagram) whose process ended, and those that played again after
    /// "Tap to reload": §14's "a killed embed recovers".
    var killedEmbeds: [Int] = []
    var replayedEmbeds: [Int] = []
    /// The taps on each embed: nothing plays before its first.
    var taps: [Int]? = nil
    /// An embed played before any tap on it (never expected: media needs the user's tap).
    var playedUntapped: [Int]? = nil
    var context: ProofContext
}

/// Embeds and memory (docs/research/messages.md §8, "Performance", and §14): ten tabs open, two
/// embeds playing, the app's memory sampled every second. A killed embed shows its card with
/// "Tap to reload" and recovers on the user's tap. While it runs a marker file stands; finding it
/// at the next launch means the app ended under the run (jetsam or a crash). WebKit's own
/// processes are measured from the Mac (docs/research/messages-proofs.md).
final class MemoryProofViewController: UIViewController, EmbedObserver {
    private weak var browser: BrowserViewController?
    private let proofs: ProofsController
    /// Two videos: a YouTube video and an Instagram reel.
    private let embedLinks = [
        URL(string: "https://www.youtube.com/watch?v=9bZkp7q19f0")!,
        URL(string: "https://www.instagram.com/reel/DDmBy_zRria/")!,
    ]
    /// Ten sites with real pages, for the open tabs.
    private let sites = [
        "https://www.apple.com", "https://en.wikipedia.org/wiki/Moon", "https://www.nytimes.com",
        "https://www.bbc.com/news", "https://github.com", "https://www.nasa.gov", "https://www.theverge.com",
        "https://www.reddit.com", "https://www.youtube.com", "https://www.amazon.com",
    ].compactMap(URL.init(string:))
    private let slots = [EmbedSlot(), EmbedSlot()]
    private var stages: [UIView] = []
    private var covers: [UIButton] = []
    private var webViews: [WKWebView?] = [nil, nil]
    private var recoverIntervals: [OSSignpostIntervalState?] = [nil, nil]
    private var recoverStarts: [ContinuousClock.Instant?] = [nil, nil]
    /// Reloaded after a kill, not yet seen playing again.
    private var awaitingReplay: [ContinuousClock.Instant?] = [nil, nil]
    private let status = UILabel()
    private var sampler: Task<Void, Never>?
    private var opening: Task<Void, Never>?
    private var tabsOpened = 0
    /// The user's taps on each embed.
    private var taps = [0, 0]
    private var summary: MemoryProofSummary?
    private let name: String

    init(browser: BrowserViewController, proofs: ProofsController) {
        self.browser = browser
        self.proofs = proofs
        name = "memory-\(proofs.runStamp)-\(ProofLog.stamp())"
        super.init(nibName: nil, bundle: nil)
        title = "Embeds and memory"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        Paper.apply(to: view)
        status.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        status.numberOfLines = 0
        status.textColor = Palette.inkSecondary
        status.text = "1. Open 10 tabs  2. Start  3. Tap play on one, then the other (the first pauses)  4. Kill one, tap to reload, play again  5. Stop"
        status.accessibilityIdentifier = "memoryStatus"
        var buttons: [UIButton] = []
        for (title, id, action) in [
            ("Open 10 tabs", "memoryTabs", #selector(openTabs)), ("Start", "memoryStart", #selector(start)),
            ("Kill A", "memoryKillA", #selector(killA)), ("Kill B", "memoryKillB", #selector(killB)),
            ("Stop", "memoryStop", #selector(stop)),
        ] {
            var configuration = UIButton.Configuration.gray()
            configuration.title = title
            configuration.cornerStyle = .capsule
            configuration.buttonSize = .small
            let button = UIButton(configuration: configuration)
            button.addTarget(self, action: action, for: .primaryActionTriggered)
            button.accessibilityIdentifier = id
            buttons.append(button)
        }
        let row = UIStackView(arrangedSubviews: buttons)
        row.distribution = .fillEqually
        row.spacing = Spacing.xs
        for index in 0..<2 {
            let stage = UIView()
            stage.backgroundColor = .black
            stage.layer.cornerRadius = Radius.large
            stage.layer.cornerCurve = .continuous
            stage.clipsToBounds = true
            let cover = UIButton(configuration: .filled())
            cover.configuration?.title = "Tap to reload"
            cover.configuration?.image = UIImage(systemName: "arrow.clockwise")
            cover.configuration?.imagePadding = Spacing.xs
            cover.configuration?.cornerStyle = .capsule
            cover.isHidden = true
            cover.accessibilityIdentifier = "memoryReload\(index)"
            cover.addAction(UIAction { [weak self] _ in self?.reload(index) }, for: .primaryActionTriggered)
            cover.translatesAutoresizingMaskIntoConstraints = false
            stage.addSubview(cover)
            NSLayoutConstraint.activate([
                cover.centerXAnchor.constraint(equalTo: stage.centerXAnchor),
                cover.centerYAnchor.constraint(equalTo: stage.centerYAnchor),
            ])
            stages.append(stage)
            covers.append(cover)
        }
        let embeds = UIStackView(arrangedSubviews: stages)
        embeds.axis = .vertical
        embeds.spacing = Spacing.s
        embeds.distribution = .fillEqually
        let stack = UIStackView(arrangedSubviews: [row, status, embeds])
        stack.axis = .vertical
        stack.spacing = Spacing.s
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: Spacing.l),
            stack.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -Spacing.l),
            stack.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: Spacing.s),
            stack.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -Spacing.s),
        ])
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        guard isMovingFromParent || navigationController?.isBeingDismissed == true else { return }
        stop()
    }

    // MARK: Steps

    /// Ten tabs through the normal tab path, each shown so it loads, under this screen.
    @objc private func openTabs() {
        guard browser != nil, tabsOpened == 0, opening == nil else { return }
        opening = Task { [weak self, sites] in
            for url in sites {
                guard let self, let browser = self.browser, !Task.isCancelled else { return }
                let tab = browser.session.tabs.newTab()
                browser.show(tab)
                tab.load(url)
                tabsOpened += 1
                status.text = "Opened \(tabsOpened) tabs"
                try? await Task.sleep(for: .seconds(2))
            }
            self?.status.text = "10 tabs open. Start, then tap play on one, then the other."
            self?.opening = nil
        }
    }

    @objc private func start() {
        guard let browser, sampler == nil else { return }
        for (index, url) in embedLinks.enumerated() {
            guard let link = SocialLink(url) else { continue }
            let page = EmbedHostPage(link)
            let webView = browser.session.pool.embedWebView(for: page, dark: true, in: slots[index], observer: self)
            webView.translatesAutoresizingMaskIntoConstraints = false
            stages[index].insertSubview(webView, belowSubview: covers[index])
            NSLayoutConstraint.activate([
                webView.leadingAnchor.constraint(equalTo: stages[index].leadingAnchor),
                webView.trailingAnchor.constraint(equalTo: stages[index].trailingAnchor),
                webView.topAnchor.constraint(equalTo: stages[index].topAnchor),
                webView.bottomAnchor.constraint(equalTo: stages[index].bottomAnchor),
            ])
            // The user's own taps on each embed, seen without taking them.
            let tap = PassiveTap(target: self, action: #selector(embedTapped(_:)))
            webView.addGestureRecognizer(tap)
            webViews[index] = webView
        }
        taps = [0, 0]
        summary = MemoryProofSummary(
            tabsOpened: tabsOpened, seconds: 0, bothPlayingSeconds: 0, peakFootprintMB: 0, minAvailableMB: .infinity,
            kills: [], recoveries: [], context: proofs.context()
        )
        // Written from the start, so a result always says it was measured this way.
        summary?.liveSeconds = 0
        summary?.taps = [0, 0]
        let header = "t,footprintMB,availableMB,playingA,playingB,liveTabWebViews,liveEmbeds,tapsA,tapsB,stateA,stateB,audioA,audioB"
        let name = name
        sampler = Task { [weak self, log = proofs.log] in
            // The marker: removed by Stop; still there at the next launch means the app ended.
            await log.write(["started": ProofLog.stamp()], as: "memory-running", in: .state)
            var second = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, !Task.isCancelled else { return }
                second += 1
                var playing: [Bool] = []
                var raw: [ProofPlayback] = []
                for webView in webViews {
                    let playback = await webView?.proofPlayback() ?? ProofPlayback(state: "gone", audio: nil)
                    raw.append(playback)
                    playing.append(playback.isPlaying)
                }
                // Stopped (and maybe started again) during the reads: this run is over.
                guard !Task.isCancelled else { return }
                let footprint = Self.footprintMB()
                let available = Double(os_proc_available_memory()) / 1_048_576
                let pool = self.browser?.session.pool
                let line = "\(second),\(String(format: "%.1f", footprint)),\(String(format: "%.1f", available)),\(playing[0] ? 1 : 0),\(playing[1] ? 1 : 0),\(pool?.liveTabWebViewCount ?? 0),\(pool?.liveEmbedCount ?? 0),\(taps[0]),\(taps[1])"
                    + ",\(raw[0].state),\(raw[1].state),\(raw[0].audio.map { $0 ? "1" : "0" } ?? "-"),\(raw[1].audio.map { $0 ? "1" : "0" } ?? "-")"
                await log.append(line: line, to: name, header: header)
                guard !Task.isCancelled else { return }
                if var summary {
                    for index in 0..<2 where playing[index] && taps[index] == 0 {
                        if summary.playedUntapped?.contains(index) != true { summary.playedUntapped = (summary.playedUntapped ?? []) + [index] }
                    }
                    for index in 0..<2 where playing[index] {
                        guard let since = awaitingReplay[index] else { continue }
                        awaitingReplay[index] = nil
                        let duration = ContinuousClock.now - since
                        summary.recoveries.append("embed \(index) played again \(duration.components.seconds) s after reload")
                        if !summary.replayedEmbeds.contains(index) { summary.replayedEmbeds.append(index) }
                    }
                    summary.seconds = second
                    if playing.allSatisfy({ $0 }) { summary.bothPlayingSeconds += 1 }
                    let live = webViews.allSatisfy { $0 != nil } && covers.allSatisfy(\.isHidden)
                    if live, playing.contains(true) { summary.liveSeconds = (summary.liveSeconds ?? 0) + 1 }
                    summary.peakFootprintMB = max(summary.peakFootprintMB, footprint)
                    summary.minAvailableMB = min(summary.minAvailableMB, available)
                    self.summary = summary
                }
                status.accessibilityValue = "t=\(second);playingA=\(playing[0] ? 1 : 0);playingB=\(playing[1] ? 1 : 0)"
                    + ";both=\(summary?.bothPlayingSeconds ?? 0);live=\(summary?.liveSeconds ?? 0);replayed=\(summary?.replayedEmbeds.count ?? 0)"
                    + ";tapsA=\(taps[0]);tapsB=\(taps[1]);stageA=\(stages[0].proofFrame);stageB=\(stages[1].proofFrame)"
                status.text = "t \(second) s · app \(Int(footprint)) MB · free \(Int(available)) MB · playing \(playing.map { $0 ? "▶" : "■" }.joined()) · live \(summary?.liveSeconds ?? 0) s · both \(summary?.bothPlayingSeconds ?? 0) s"
            }
        }
    }

    @objc private func embedTapped(_ tap: UITapGestureRecognizer) {
        guard let index = webViews.firstIndex(where: { $0 === tap.view }) else { return }
        taps[index] += 1
        summary?.taps = taps
    }

    @objc private func killA() { kill(0) }
    @objc private func killB() { kill(1) }

    private func kill(_ index: Int) {
        guard let browser, webViews[index] != nil else { return }
        Signposts.signposter.emitEvent(Signposts.proofEmbedKill, "\(index)")
        let slot = slots[index]
        Task { [weak self, pool = browser.session.pool] in
            // Each way tried and whether WebKit told of the end (the Duo's first run never did).
            let kill = await pool.killEmbedProcess(in: slot)
            self?.summary?.kills.append("\(ProofLog.stamp()) embed \(index) \(kill.ended ? "killed" : "NOT killed"): \(kill.how)")
        }
    }

    /// The user's tap on "Tap to reload": the host page loads again; the user plays again.
    private func reload(_ index: Int) {
        guard let browser else { return }
        covers[index].isHidden = true
        recoverStarts[index] = .now
        awaitingReplay[index] = .now
        recoverIntervals[index] = Signposts.signposter.beginInterval(Signposts.proofEmbedRecover)
        browser.session.pool.reloadEmbed(in: slots[index])
    }

    @objc private func stop() {
        opening?.cancel()
        opening = nil
        guard let sampler else { return }
        sampler.cancel()
        self.sampler = nil
        for slot in slots { browser?.session.pool.releaseEmbedWebView(in: slot) }
        webViews = [nil, nil]
        let summary = summary
        let name = name
        Task { [log = proofs.log] in
            await log.remove("memory-running.json", in: .state)
            if let summary { await log.write(summary, as: name) }
        }
        status.text = "Stopped. \(summary?.liveSeconds ?? 0) s with both live and one playing (\(summary?.bothPlayingSeconds ?? 0) s both playing); peak \(Int(summary?.peakFootprintMB ?? 0)) MB."
    }

    func embed(_ slot: EmbedSlot, did event: EmbedEvent) {
        guard let index = slots.firstIndex(of: slot) else { return }
        switch event {
        case .processTerminated:
            // The card's stand-in with "Tap to reload" (docs/research/messages.md §8).
            covers[index].isHidden = false
            summary?.kills.append("\(ProofLog.stamp()) embed \(index) process ended")
            if summary?.killedEmbeds.contains(index) == false { summary?.killedEmbeds.append(index) }
        case .message(.frameLoad):
            if let start = recoverStarts[index] {
                let duration = ContinuousClock.now - start
                let ms = Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
                summary?.recoveries.append("embed \(index) reloaded in \(Int(ms)) ms")
                if let interval = recoverIntervals[index] { Signposts.signposter.endInterval(Signposts.proofEmbedRecover, interval) }
                recoverIntervals[index] = nil
                recoverStarts[index] = nil
            }
        case .evicted:
            webViews[index] = nil
        default:
            break
        }
    }

    /// The app's own memory as iOS counts it against its limit (`phys_footprint`).
    nonisolated static func footprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : 0
    }
}
#endif
