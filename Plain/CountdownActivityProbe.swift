#if DEBUG && canImport(ActivityKit) && os(iOS)
import Foundation
import Messages
import PlainShared
import UIKit

/// DEBUG-only device probe for countdown Live Activities (`-PlainActivityProbe <phase>`).
/// Exercises `SystemActivityKit` over `CountdownActivityKitCore` directly with no account,
/// no server, and no Messages state.
enum CountdownActivityProbe {
    static let argument = "-PlainActivityProbe"
    static let accountTag = "probe"
    static let labelIdentifier = "activity.probe"

    static func requestedPhase(in arguments: [String]) -> String? {
        guard let index = arguments.firstIndex(of: argument),
              arguments.indices.contains(index + 1)
        else { return nil }
        return arguments[index + 1]
    }

    static func run(phase: String) async -> String {
        switch phase {
        case "start":
            return await runStart()
        case "check":
            return await runCheck()
        case "end":
            return await runEnd()
        case "show":
            return await runShow(style: ProcessInfo.processInfo.environment["PLAIN_ACTIVITY_PROBE_STYLE"]
                ?? argumentValue("-PlainActivityProbeStyle") ?? "answer")
        default:
            return "phase=\(phase) error=unknownPhase done"
        }
    }

    private static func runStart() async -> String {
        let kit = SystemActivityKit(clock: nil, recordStore: nil)
        let wallNowMs = CountdownActivityMapping.milliseconds(fromUnixSeconds: Date().timeIntervalSince1970)
        let endServerMs = wallNowMs + 150_000
        let staleWallMs = endServerMs
        let wallPlus = wallNowMs.addingReportingOverflow(999)
        let wallSecCeil = Int64(clamping: (wallPlus.overflow ? UInt64.max : wallPlus.partialValue) / 1_000)
        let stampAdd = wallSecCeil.addingReportingOverflow(60)
        let verificationStamp = stampAdd.overflow ? Int64.max : stampAdd.partialValue

        let request = CountdownActivityStartRequest(
            accountTag: accountTag,
            key: "probe-\(UUID().uuidString)",
            endServerMs: endServerMs,
            staleWallMs: staleWallMs,
            initialStamp: verificationStamp - 1,
            startIntentID: UUID().uuidString
        )

        do {
            let started = try await kit.start(request)
            let verifyContent = CountdownCardContent(
                endServerMs: endServerMs,
                zero: false,
                stamp: verificationStamp
            )
            let readback = try await kit.update(
                cardID: started.id,
                content: verifyContent,
                staleWallMs: staleWallMs,
                timestampSeconds: verificationStamp
            )
            let verified = readback?.content.stamp == verificationStamp
            let live = await probeLiveCount(in: kit)
            return "phase=start verified=\(verified) live=\(live) done"
        } catch {
            let live = await probeLiveCount(in: kit)
            return "phase=start verified=false live=\(live) error=\(error.localizedDescription) done"
        }
    }

    /// The records file: empty when there is none, nil when it exists and cannot be read (the
    /// probe then writes nothing, so a real card's record is never lost).
    private static func readRecords(_ file: URL) -> [String: CountdownActivityRecord]? {
        guard FileManager.default.fileExists(atPath: file.path) else { return [:] }
        guard let data = try? Data(contentsOf: file) else { return nil }
        return try? JSONDecoder().decode([String: CountdownActivityRecord].self, from: data)
    }

    private static func argumentValue(_ name: String) -> String? {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: name), arguments.indices.contains(index + 1) else { return nil }
        return arguments[index + 1]
    }

    /// Design proof (countdown-activity-v2): ends any probe card, then starts cards in one look,
    /// each with an App Group record so the card draws its words, sender and buttons as a real
    /// one does. Styles: `answer` (someone's countdown with In / Late / Can't, In chosen), `mine`
    /// (one's own, past an hour, who is in), `long` (a message cut for the card), `now` (at zero),
    /// `two` (two at once: the island goes narrow).
    private static func runShow(style: String) async -> String {
        _ = await runEnd()
        let kit = SystemActivityKit(clock: nil, recordStore: nil)
        let now = Date().timeIntervalSince1970
        struct Card { var label: String; var short: String?; var sender: String?; var mine: Bool; var going: [String]; var answer: String?; var seconds: Double; var zero: Bool }
        let answer = Card(label: "Rocket League at 9", short: nil, sender: "Ana", mine: false, going: [], answer: "in", seconds: 18 * 60 + 42, zero: false)
        let mine = Card(label: "Squads tonight", short: nil, sender: nil, mine: true, going: ["Ana", "Leo"], answer: nil, seconds: 3900, zero: false)
        let long = Card(
            label: "Rocket League at nine, bring snacks and the good controller", short: "Rocket League at nine, bring…",
            sender: "Leo", mine: false, going: [], answer: nil, seconds: 9 * 60 + 5, zero: false
        )
        let cards: [Card] = switch style {
        case "mine": [mine]
        case "long": [long]
        case "now": [Card(label: "I'm on", short: nil, sender: "Ana", mine: false, going: [], answer: "late", seconds: 1, zero: true)]
        case "two": [answer, mine]
        default: [answer]
        }
        // The widget extension reads the group's real folder (an isolated run's app does not), so
        // the probe writes there, next to whatever real cards' records are there: it adds its
        // own, never replaces.
        guard let file = AppGroup.realContainerURLForProbe?.appending(path: "countdowns.json"),
              var records = readRecords(file)
        else { return "phase=show style=\(style) error=unreadableRecords done" }
        var started = 0
        for (index, card) in cards.enumerated() {
            let key = "probe-\(index)-\(UUID().uuidString)"
            let endMs = CountdownActivityMapping.milliseconds(fromUnixSeconds: now + card.seconds)
            records[key] = CountdownActivityRecord(
                key: key, conversationID: UUID().uuidString, messageID: UUID().uuidString, label: card.label, sender: card.sender,
                start: now - 120, canAnswer: !card.mine, answer: card.answer, rev: 1, offset: 0, accountTag: accountTag,
                goingNames: card.going, isMine: card.mine, shortLabel: card.short
            )
            // Merged again right before the write, so a real card's record written meanwhile stays.
            guard let current = readRecords(file), let data = try? JSONEncoder().encode(current.merging(records) { _, probe in probe }) else {
                return "phase=show style=\(style) error=unreadableRecords done"
            }
            do { try data.write(to: file, options: .atomic) } catch { return "phase=show style=\(style) error=recordWrite done" }
            let stamp = Int64(ceil(now)) + 60
            let request = CountdownActivityStartRequest(
                accountTag: accountTag, key: key, endServerMs: endMs, staleWallMs: endMs + 900_000,
                initialStamp: stamp - 1, startIntentID: UUID().uuidString
            )
            guard let card0 = try? await kit.start(request) else { continue }
            _ = try? await kit.update(
                cardID: card0.id, content: CountdownCardContent(endServerMs: endMs, zero: card.zero, stamp: stamp),
                staleWallMs: endMs + 900_000, timestampSeconds: stamp
            )
            started += 1
        }
        let live = await probeLiveCount(in: kit)
        return "phase=show style=\(style) started=\(started) live=\(live) done"
    }

    private static func runCheck() async -> String {
        let kit = SystemActivityKit(clock: nil, recordStore: nil)
        let live = await probeLiveCount(in: kit)
        return "phase=check live=\(live) done"
    }

    private static func runEnd() async -> String {
        let kit = SystemActivityKit(clock: nil, recordStore: nil)
        let probeCards = await kit.liveActivities().filter { $0.accountTag == accountTag }
        let endStamp = Int64(ceil(Date().timeIntervalSince1970)) + 61
        for card in probeCards {
            try? await kit.end(cardID: card.id, timestampSeconds: endStamp)
        }
        // The probe's records go with its cards (a real record never has the probe's tag).
        if let file = AppGroup.realContainerURLForProbe?.appending(path: "countdowns.json"), let all = readRecords(file) {
            let kept = all.filter { $0.value.accountTag != accountTag }
            if kept.isEmpty { try? FileManager.default.removeItem(at: file) } else if let out = try? JSONEncoder().encode(kept) { try? out.write(to: file, options: .atomic) }
        }
        let deadline = ContinuousClock.now + .seconds(5)
        var live = await probeLiveCount(in: kit)
        while live > 0, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(250))
            live = await probeLiveCount(in: kit)
        }
        return "phase=end live=\(live) done"
    }

    private static func probeLiveCount(in kit: SystemActivityKit) async -> Int {
        await kit.liveActivities().filter { $0.accountTag == accountTag }.count
    }
}

final class CountdownActivityProbeViewController: UIViewController {
    private let phase: String
    private let label = UILabel()
    private var started = false

    init(phase: String) {
        self.phase = phase
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        label.accessibilityIdentifier = CountdownActivityProbe.labelIdentifier
        label.numberOfLines = 0
        label.textAlignment = .center
        label.font = .monospacedSystemFont(ofSize: 15, weight: .regular)
        label.text = "phase=\(phase) running"
        label.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(label)
        NSLayoutConstraint.activate([
            label.centerYAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerYAnchor),
            label.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 20),
            label.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -20),
        ])
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !started else { return }
        started = true
        let phase = self.phase
        Task { [weak self] in
            let result = await CountdownActivityProbe.run(phase: phase)
            self?.label.text = result
        }
    }
}
#endif
