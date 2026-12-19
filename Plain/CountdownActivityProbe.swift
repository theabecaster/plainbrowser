#if DEBUG && canImport(ActivityKit) && os(iOS)
import FeatureUI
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
        case "answers":
            return runAnswers()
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
            return "phase=start verified=\(verified) live=\(live) id=\(started.id) done"
        } catch {
            let live = await probeLiveCount(in: kit)
            return "phase=start verified=false live=\(live) error=\(error.localizedDescription) done"
        }
    }

    /// Changes the records file under the app's record lock (`SystemCountdownRecordStore`'s
    /// `record.lock`, which every app writer takes). A file that exists and cannot be read is
    /// left alone (false), so a real card's record is never lost.
    private static func updateRecords(_ file: URL, _ change: (inout [String: CountdownActivityRecord]) -> Void) -> Bool {
        guard let lockURL = SystemCountdownRecordStore.defaultLockURL(for: file) else { return false }
        try? FileManager.default.createDirectory(at: lockURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fd = open(lockURL.path, O_CREAT | O_RDWR, 0o644)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        // SharedFileLock: under a background assertion, as every App Group lock (0xdead10cc).
        return SharedFileLock.withLock(fd: fd, reason: "Plain countdown probe", wait: .seconds(15)) {
            changeLocked(file, change)
        } ?? false
    }

    private static func changeLocked(_ file: URL, _ change: (inout [String: CountdownActivityRecord]) -> Void) -> Bool {
        var records: [String: CountdownActivityRecord] = [:]
        do {
            let data = try Data(contentsOf: file)
            guard let decoded = try? JSONDecoder().decode([String: CountdownActivityRecord].self, from: data) else { return false }
            records = decoded
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            // Confirmed missing: start empty.
        } catch {
            return false
        }
        change(&records)
        if records.isEmpty {
            try? FileManager.default.removeItem(at: file)
            return true
        }
        guard let data = try? JSONEncoder().encode(records) else { return false }
        return (try? data.write(to: file, options: .atomic)) != nil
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
    private static func runShow(style requested: String) async -> String {
        _ = await runEnd()
        // Answers left from an earlier run would make `answers` pass without a tap.
        if let answers = answersFile, case .absent = probeRead(answers) {} else if answersFile != nil {
            return "phase=show style=\(requested) error=staleAnswers done"
        }
        if let mode = argumentValue("-PlainActivityProbeAnswer"), let file = answerModeFile {
            try? Data(mode.utf8).write(to: file, options: .atomic)
        }
        // "<style>@<icon>" draws the card in that app icon's colors (countdown-card-colors): the
        // probe writes the card's icon to the group's real folder; `end` puts the app's own back.
        let parts = requested.split(separator: "@", maxSplits: 1).map(String.init)
        let style = parts.first ?? requested
        if parts.count == 2, let folder = AppGroup.realContainerURLForProbe {
            let file = folder.appending(path: CountdownCardIconFile.name)
            let backup = folder.appending(path: CountdownCardIconFile.name + ".probe")
            // The word that was there (or that there was none) is kept once, for `end`; without a
            // kept copy the probe changes nothing.
            var kept: Bool
            switch probeRead(backup) {
            case .data: kept = true
            case .absent:
                let before: Data? = switch probeRead(file) {
                case .data(let data): data
                case .absent: Data("-".utf8)
                case .unreadable: nil
                }
                kept = before.map { (try? $0.write(to: backup, options: .atomic)) != nil } ?? false
            case .unreadable: kept = false
            }
            let icon = CountdownCardIcon(storedValue: parts[1])
            if kept { CountdownCardIconFile.write(icon, to: file) }
            // The card must wear the asked icon, or the picture would lie about it.
            guard kept, CountdownCardIconFile.read(from: file) == icon else {
                return "phase=show style=\(requested) error=iconWord done"
            }
        }
        let kit = SystemActivityKit(clock: nil, recordStore: nil)
        let now = Date().timeIntervalSince1970
        struct Card {
            var label: String; var short: String?; var sender: String?; var mine: Bool; var going: [String]; var answer: String?
            var seconds: Double; var zero: Bool
            /// The made-up portrait's hue (`FixturePhotos.portrait`); nil: the initial on its wash.
            var photo: CGFloat? = 0.04
            var group: String? = nil
            /// Without the words (a hidden message, Show Previews Never): no label, sender or face.
            var words = true
        }
        let answer = Card(label: "Rocket League at 9", short: nil, sender: "Ana", mine: false, going: [], answer: "in", seconds: 18 * 60 + 42, zero: false)
        let mine = Card(label: "Squads tonight", short: nil, sender: nil, mine: true, going: ["Ana", "Leo"], answer: nil, seconds: 3900, zero: false, photo: 0.58)
        let long = Card(
            label: "Rocket League at nine, bring snacks and the good controller", short: "Rocket League at nine, bring snacks and the…",
            sender: "Leo", mine: false, going: [], answer: nil, seconds: 9 * 60 + 5, zero: false, photo: 0.33
        )
        let cards: [Card] = switch style {
        case "mine": [mine]
        // The longest a countdown can run: 4 hours and three +5 min.
        case "max": [Card(label: "Raid night", short: nil, sender: "Leo", mine: false, going: [], answer: nil, seconds: 4 * 3600 + 15 * 60, zero: false)]
        case "alone": [Card(label: "On in 20 min", short: nil, sender: nil, mine: true, going: [], answer: nil, seconds: 19 * 60 + 12, zero: false, photo: 0.58)]
        case "long": [long]
        case "nophoto": [Card(label: "Pizza in 10", short: nil, sender: "Marta", mine: false, going: [], answer: nil, seconds: 9 * 60 + 40, zero: false, photo: nil)]
        case "group": [Card(
            label: "Ranked at 9", short: nil, sender: "Leo", mine: false, going: [], answer: nil, seconds: 14 * 60 + 3, zero: false, photo: 0.33,
            group: "Squad"
        )]
        case "hidden": [Card(label: "", short: nil, sender: nil, mine: false, going: [], answer: nil, seconds: 12 * 60 + 8, zero: false, words: false)]
        // Running, not answered yet (the answers all quiet).
        case "open": [Card(label: "Rocket League at 9", short: nil, sender: "Ana", mine: false, going: [], answer: nil, seconds: 18 * 60 + 42, zero: false)]
        // The first countdown this account can answer: its headline says who started it
        // (countdown-answers-clear); every other look is drawn as after the moment was had.
        case "first": [Card(label: "Rocket League at 9", short: nil, sender: "Ana", mine: false, going: [], answer: nil, seconds: 18 * 60 + 42, zero: false)]
        case "now": [Card(label: "I'm on", short: nil, sender: "Ana", mine: false, going: [], answer: "late", seconds: 1, zero: true)]
        // Drawn just above a digit boundary, so it ticks across it: 10:08 to 9:5x, 1:00:08 to 59:5x
        // (the island's gradient is sized when drawn; the digits must stay whole at its trailing edge).
        case "tenmin": [Card(label: "On in 10", short: nil, sender: nil, mine: true, going: [], answer: nil, seconds: 10 * 60 + 8, zero: false, photo: 0.58)]
        case "hour": [Card(label: "On in an hour", short: nil, sender: nil, mine: true, going: [], answer: nil, seconds: 3600 + 8, zero: false, photo: 0.58)]
        // The narrow island's minutes only: 100:08 to 99:5x.
        case "hundredmin": [Card(label: "Later", short: nil, sender: nil, mine: true, going: [], answer: nil, seconds: 100 * 60 + 8, zero: false, photo: 0.58)]
        case "two": [answer, mine]
        default: [answer]
        }
        // The widget extension reads the group's real folder (an isolated run's app does not), so
        // the probe writes there, next to whatever real cards' records are there: it adds its
        // own, never replaces.
        guard let file = AppGroup.realContainerURLForProbe?.appending(path: "countdowns.json") else {
            return "phase=show style=\(style) error=noAppGroup done"
        }
        // The probe's own tag only (never a real account's) in or out of the had list.
        let taughtFile = file.deletingLastPathComponent().appending(path: CountdownIntroFile.name)
        var taught = CountdownIntroFile.tags(from: taughtFile)
        if style == "first" { taught.remove(accountTag) } else { taught.insert(accountTag) }
        try? Data(taught.sorted().joined(separator: "\n").utf8).write(to: taughtFile, options: .atomic)
        var started = 0
        for (index, card) in cards.enumerated() {
            let key = "probe-\(index)-\(UUID().uuidString)"
            let endMs = CountdownActivityMapping.milliseconds(fromUnixSeconds: now + card.seconds)
            // The photo is made into the card's thumbnail by the same code the record writer uses.
            var photoID: String?
            if card.words, let hue = card.photo, let jpeg = FixturePhotos.portrait(hue: hue) {
                let id = "probe\(Int(hue * 100))"
                let source = FileManager.default.temporaryDirectory.appending(path: "\(id).jpg")
                if (try? jpeg.write(to: source, options: .atomic)) != nil,
                   let target = CountdownCardPhotos.url(in: CountdownCardPhotos.directory(forRecordsFile: file), accountTag: accountTag, photo: id),
                   CountdownCardThumbnail.write(from: source, to: target) {
                    photoID = id
                }
                try? FileManager.default.removeItem(at: source)
            }
            let name = card.mine ? "Abe" : (card.sender ?? "")
            let face = card.words ? CountdownCardFace(
                photo: photoID, initial: CountdownCardFace.initial(of: name), wash: name.unicodeScalars.reduce(0) { $0 + Int($1.value) } % CountdownCardStyle.washes.count,
                group: card.group, sensitive: false
            ) : nil
            let record = CountdownActivityRecord(
                key: key, conversationID: UUID().uuidString, messageID: UUID().uuidString, label: card.words ? card.label : nil,
                sender: card.words ? card.sender : nil, start: now - 120, canAnswer: !card.mine, answer: card.answer, rev: 1, offset: 0,
                accountTag: accountTag, goingNames: card.words ? card.going : [], isMine: card.mine, shortLabel: card.words ? card.short : nil,
                face: face
            )
            // Only the probe's own entry changes, under the app's record lock, so a real card's
            // record is never lost or brought back.
            guard updateRecords(file, { $0[key] = record }) else { return "phase=show style=\(style) error=recordWrite done" }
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
        return "phase=show style=\(requested) started=\(started) live=\(live) done"
    }

    /// The file where a probe card's buttons leave their answers (`takeAnswer`), in the group's
    /// real folder next to the probe's records; `show` and `end` remove it.
    private static var answersFile: URL? {
        AppGroup.realContainerURLForProbe?.appending(path: "countdown-probe-answers.txt")
    }

    /// How a probe card's answers are taken (countdown-answer-pending): "<seconds>:<taken|refused>"
    /// from `show`'s `-PlainActivityProbeAnswer`, kept in the group's real folder because the
    /// card's button may run in a process launched without the probe's arguments. Absent: taken at
    /// once.
    private static var answerModeFile: URL? {
        AppGroup.realContainerURLForProbe?.appending(path: "countdown-probe-answer-mode.txt")
    }

    /// A probe card's button reached Plain (`CountdownAnswerIntent` through
    /// `CountdownActivityActions`): the answer is written down for `answers`, the card waits as
    /// the answer mode says, then its record takes the answer (taken) or keeps its own (refused).
    /// Nil for every real card (its tag is never the probe's).
    static func isProbeCard(key: String, accountTag: String?) -> Bool {
        accountTag == self.accountTag && key.hasPrefix("probe-")
    }

    static func takeAnswer(key: String, answer: String, accountTag: String?) async -> CountdownCardAnswerFlow.Outcome? {
        guard isProbeCard(key: key, accountTag: accountTag), let file = answersFile else { return nil }
        var lines = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        lines += answer + "\n"
        try? Data(lines.utf8).write(to: file, options: .atomic)
        let mode = answerModeFile.flatMap { try? String(contentsOf: $0, encoding: .utf8) }?
            .trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ":").map(String.init) ?? []
        let wait = mode.first.flatMap(Double.init) ?? 0
        if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
        if mode.count == 2, mode[1] == "refused" { return .refused }
        if let records = AppGroup.realContainerURLForProbe?.appending(path: "countdowns.json") {
            _ = updateRecords(records) { all in
                all[key]?.answer = answer
                all[key]?.rev += 1
            }
        }
        return .taken
    }

    /// The answers the probe cards' buttons sent, in order ("in,late,out").
    private static func runAnswers() -> String {
        let text = answersFile.flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
        let answers = text.split(separator: "\n").joined(separator: ",")
        return "phase=answers got=\(answers.isEmpty ? "none" : answers) done"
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
        // The probe's records go with its cards (a real record never has the probe's tag), and the
        // card's icon word is what it was before the probe ("-": there was none).
        if let folder = AppGroup.realContainerURLForProbe {
            let file = folder.appending(path: CountdownCardIconFile.name)
            let backup = folder.appending(path: CountdownCardIconFile.name + ".probe")
            if case .data(let before) = probeRead(backup) {
                // The kept copy goes only once the word is back.
                let restored: Bool
                if before == Data("-".utf8) {
                    if case .absent = probeRead(file) { restored = true } else {
                        restored = (try? FileManager.default.removeItem(at: file)) != nil
                    }
                } else {
                    restored = (try? before.write(to: file, options: .atomic)) != nil
                }
                if restored { try? FileManager.default.removeItem(at: backup) }
            }
        }
        if let answers = answersFile { try? FileManager.default.removeItem(at: answers) }
        if let mode = answerModeFile { try? FileManager.default.removeItem(at: mode) }
        if let file = AppGroup.realContainerURLForProbe?.appending(path: "countdowns.json") {
            _ = updateRecords(file) { records in records = records.filter { $0.value.accountTag != accountTag } }
            if let photos = CountdownCardPhotos.directory(forRecordsFile: file) {
                try? FileManager.default.removeItem(at: photos.appending(path: accountTag, directoryHint: .isDirectory))
            }
        }
        let deadline = ContinuousClock.now + .seconds(5)
        var live = await probeLiveCount(in: kit)
        while live > 0, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(250))
            live = await probeLiveCount(in: kit)
        }
        return "phase=end live=\(live) done"
    }

    private enum ProbeRead { case data(Data), absent, unreadable }

    /// A file's bytes, or that it is surely not there (file-not-found), or that it cannot be read.
    private static func probeRead(_ url: URL) -> ProbeRead {
        do {
            return .data(try Data(contentsOf: url))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return .absent
        } catch {
            return .unreadable
        }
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
