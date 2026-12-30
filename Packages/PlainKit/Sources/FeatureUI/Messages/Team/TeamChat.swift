import BrowserCore
import Foundation
import MessagesCore
import Observation
import os
import PerfSignposts

// Plain Team's help chat. A question is answered from the help on the phone or, once the person
// allows it, by Plain's AI, with the phone's own line as the fallback. Questions and answers stay
// in a help log on this phone: they are not messages, never in the history log or a backup. Once
// the welcome that says Abe can read this chat was on screen here, each later question and the
// answer shown go to Plain Team for him (TeamChat+Log.swift).

nonisolated public struct TeamEntry: Codable, Hashable, Sendable, Identifiable {
    public enum Role: String, Codable, Sendable { case me, assistant }

    public enum ReportState: String, Codable, Sendable {
        case ready
        /// Tapped; offline it waits like any message.
        case sending
        case sent
    }

    public var id: UUID
    public var date: Date
    public var role: Role
    public var text: String
    /// Catalog ids: none, one, or two for the "which one?" form.
    public var places: [String]
    /// Exactly what Send to Abe sends.
    public var report: TeamReportDraft?
    public var reportState: ReportState?
    /// The outbox id of the sent report, so its state settles after a relaunch too.
    public var reportClient: String?
    /// The last send did not go: the card says "Couldn't send" and offers Try Again.
    public var reportFailed: Bool?
    /// A consent card in an older build's log: read only to drop it.
    public var consent: TeamConsentCard?
    /// 1: the help on the phone; 2: the cloud.
    public var layer: Int
    /// A question with no answer yet: an app ended mid-wait answers it from the phone at the next open.
    public var owed: Bool?
    /// The AI wrote it: the server said so (`team_a`'s `ai`), never the text.
    public var ai: Bool?
    /// Asked after this device showed the welcome that says Abe can read the chat: it and the answer
    /// shown go to Plain Team for him (TeamChat+Log.swift).
    public var log: Bool?
    public var device: TeamDeviceCard?
    /// A status line, not an answer (the unavailable and blocked lines): no caption under it.
    public var status: Bool?
    /// The card that asks whether Plain's AI may answer.
    public var aiCard: TeamAICard?
    /// The signed envelope of an answer Plain Team sent, for a report of it: kept 30 days
    /// (`TeamLogEvidence`), and gone with the entry, the chat and the account.
    public var evidence: Data?

    public init(id: UUID = UUID(), date: Date = Date(), role: Role, text: String, places: [String] = [], report: TeamReportDraft? = nil,
                consent: TeamConsentCard? = nil, layer: Int = 1, ai: Bool = false, device: TeamDeviceCard? = nil, aiCard: TeamAICard? = nil) {
        self.id = id
        self.date = date
        self.role = role
        self.text = text
        self.places = places
        self.report = report
        reportState = report == nil ? nil : .ready
        self.consent = consent
        self.layer = layer
        self.ai = ai ? true : nil
        self.device = device
        self.aiCard = aiCard
    }
}

/// Plain Team's ask for the device details. Nothing goes before Share; after a choice the card
/// folds to a capsule and the details never show as a message.
nonisolated public struct TeamDeviceCard: Codable, Hashable, Sendable {
    public enum Choice: String, Codable, Sendable { case shared, declined }

    /// The `team_q` id of the question the ask came for: Share or Not Now answers it.
    public var questionID: String
    /// The phone answers it when no answer comes after the choice.
    public var question: String
    public var reason: TeamDeviceReason
    /// Exactly what Share sends, fixed when the card is made.
    public var details: TeamDeviceDetails
    public var choice: Choice?
    /// The entry that asked the question (nil in older logs): the answer shown after the choice goes to
    /// Abe's reading log with it.
    public var asker: UUID?

    public init(
        questionID: String, question: String, reason: TeamDeviceReason, details: TeamDeviceDetails, choice: Choice? = nil, asker: UUID? = nil
    ) {
        self.questionID = questionID
        self.question = question
        self.reason = reason
        self.details = details
        self.choice = choice
        self.asker = asker
    }
}

/// All a report card shows and sends, fixed when the card is made; only the subject and the words
/// can be edited.
nonisolated public struct TeamReportDraft: Codable, Hashable, Sendable {
    public var id: String
    public var subject: String
    public var words: String
    public var facts: TeamDeviceFacts?

    public init(id: String = UUID().uuidString.lowercased(), subject: String, words: String, facts: TeamDeviceFacts? = nil) {
        self.id = id
        self.subject = Self.clamp(subject, FixedChoices.teamReportSubjectMaxScalars)
        self.words = Self.clamp(words, FixedChoices.teamReportWordsMaxScalars)
        self.facts = facts
    }

    /// At most `max` Unicode scalars, so what the card shows is what goes.
    public static func clamp(_ s: String, _ max: Int) -> String {
        guard s.unicodeScalars.count > max else { return s }
        var out = String.UnicodeScalarView()
        out.append(contentsOf: s.unicodeScalars.prefix(max))
        return String(out)
    }

    /// Whether the card shows the subject: only one the person wrote (Edit) that is not the words
    /// again. Otherwise the quote under it already shows them, and the subject still goes as the mail's
    /// subject.
    public var showsSubject: Bool {
        subject != Self.subject(from: words) && Self.plain(subject) != Self.plain(words)
    }

    /// Lowercased, punctuation dropped ("don't" is "dont"), words one space apart: how two texts are
    /// compared.
    static func plain(_ s: String) -> String {
        var kept = String.UnicodeScalarView()
        for scalar in s.lowercased().unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                kept.append(scalar)
            } else if CharacterSet.whitespacesAndNewlines.contains(scalar) {
                kept.append(" ")
            }
        }
        return String(kept).split(separator: " ").joined(separator: " ")
    }

    public static func subject(from words: String) -> String {
        let first = words.split(whereSeparator: { ".!?\n".contains($0) }).first.map(String.init) ?? words
        let picked = first.split(separator: " ").prefix(8).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard let head = picked.first else { return "Problem" }
        return clamp(head.uppercased() + picked.dropFirst(), FixedChoices.teamReportSubjectMaxScalars)
    }
}

/// Asks once whether Plain's AI answers (App Review 5.1.2(i)), under the person's first question,
/// which waits on it with any asked meanwhile. After a choice it folds to one line, which opens the
/// card again.
nonisolated public struct TeamAICard: Codable, Hashable, Sendable {
    public enum Answer: String, Codable, Sendable { case yes, no }
    public var id: UUID
    /// The first question's: `en` or `es`.
    public var lang: String
    public var answer: Answer?
    /// The entries whose questions wait on it, in the order asked.
    public var held: [UUID]

    public init(id: UUID = UUID(), lang: String, answer: Answer? = nil, held: [UUID]) {
        self.id = id
        self.lang = lang
        self.answer = answer
        self.held = held
    }
}

/// An older build's consent card, decoded only so the chat can drop it.
nonisolated public struct TeamConsentCard: Codable, Hashable, Sendable {
    public enum Answer: String, Codable, Sendable { case yes, no }
    public var provider: String
    public var question: String
    public var answer: Answer?
    public var later: [String]?
    public var askers: [UUID?]?
}

/// The person's choice about Plain's AI. The provider is always `auto`: the phone never knows it. A
/// choice made on an older card version counts as none. `epoch` is the time of the choice in
/// milliseconds and only grows on any device of the account, so the bot keeps the newest.
nonisolated public struct TeamConsent: Codable, Hashable, Sendable {
    public var provider: String
    public var yes: Bool
    public var cardVersion: Int
    public var epoch: Int
    /// With a yes, every no with a lower epoch is older than it: the newest no this phone knew of when
    /// the person chose, or the yes Plain Team told; nil with none.
    public var after: Int?
    /// This phone's own choice, not yet queued: Plain Team's word does not change it, and it goes
    /// again.
    public var unsent: Bool?
}

/// What the chat needs from the network and the account; the real service and the fixtures conform.
@MainActor
public protocol TeamChatTransport: AnyObject {
    func isTrusted() async -> Bool
    /// The cloud provider while the server lets cloud answers run, else nil.
    func assistOffer() async -> TeamAssistOffer?
    /// Queues a typed body under `clientID` (the same id twice is one item) and returns its client id.
    /// `stillWanted` is asked right before it is queued: false sends nothing.
    func send(_ body: Data, clientID: String?, stillWanted: @escaping @MainActor () -> Bool) async throws -> String
    /// An id the device does not know is missing.
    func states(_ ids: [String]) async -> [String: TeamSendState]
    var onAnswer: (@MainActor (TeamAnswer) -> Void)? { get set }
    /// `isTrusted` from what this phone already stored, for the chat's first frame (nil: not known
    /// yet).
    func trustNow() -> Bool?
    /// As last read (outer nil: never read in this run).
    func cachedOffer() -> TeamAssistOffer??
    func isOffline() -> Bool
    /// This account blocked Plain Team: nothing goes to it and nothing that would send is offered.
    func isBlocked() -> Bool
}

extension TeamChatTransport {
    public func trustNow() -> Bool? { nil }
    public func cachedOffer() -> TeamAssistOffer?? { nil }
    public func isOffline() -> Bool { false }
    public func isBlocked() -> Bool { false }
}

/// The build and device facts a report and a question carry. No model: only a device card adds it.
nonisolated public struct TeamDeviceFacts: Codable, Hashable, Sendable {
    public var version: String
    public var build: Int
    public var ios: String
    /// `phone-small`, `phone-large`, `tablet`.
    public var device: String
    public var lang: String

    public init(version: String, build: Int, ios: String, device: String, lang: String) {
        self.version = version
        self.build = build
        self.ios = ios
        self.device = device
        self.lang = lang
    }

    public static func deviceClass(width: CGFloat, isPad: Bool) -> String {
        isPad ? "tablet" : (width < 390 ? "phone-small" : "phone-large")
    }

    /// "Plain 1.0 (…) · iOS 27.2 · iPhone, large screen · English": the line the report card shows,
    /// exactly what goes.
    public var line: String {
        let device = switch device {
        case "tablet": "iPad"
        case "phone-small": "iPhone, small screen"
        default: "iPhone, large screen"
        }
        let language = Locale(identifier: "en").localizedString(forLanguageCode: lang) ?? lang
        return "Plain \(version) (\(build)) · iOS \(ios) · \(device) · \(language)"
    }
}

private struct CloudWait {
    var question: String
    var asker: UUID?
    var fallback: TeamEntry
    var epoch: Int
    var deadline: Task<Void, Never>
    var interval: OSSignpostIntervalState
    /// `teamDevice` for the answer after a device card's choice.
    var signpost: StaticString = Signposts.teamAnswer
    /// The answer after a device card's choice: never another ask.
    var afterDevice = false
}

@MainActor
@Observable
public final class TeamChat {
    public let conversation: UUID
    public internal(set) var entries: [TeamEntry] = []
    /// The typing dots show.
    public private(set) var isWriting = false
    /// Opened with nothing in it yet: the welcome's place shows as loading for `teamWelcomeWait`. A
    /// chat got back after a delete gets no welcome: the wait ends and it is empty.
    public private(set) var awaitsWelcome = false
    /// False for a chat started again after a delete. Set before the chat loads.
    public var expectsWelcome = true
    public var isBlockedNow: Bool { transport.isBlocked() }
    /// Plain Team's key is the shipped one.
    public private(set) var isTrusted = false
    /// Whether `isTrusted` is known yet: a question asked before waits for it.
    public private(set) var trustKnown = false
    /// The person said yes and the server allows it.
    public private(set) var answersWithAI = false
    public private(set) var provider: String?
    public private(set) var consent: TeamConsent?

    /// The line under Plain Team's name. Nothing before a choice, so it never contradicts the welcome.
    public var label: String? {
        guard isTrusted else { return TeamWording.automaticAnswers }
        switch aiChoice {
        case true?: return TeamWording.answersWithAI
        case false?: return TeamWording.automaticAnswers
        case nil: return nil
        }
    }

    /// The account's choice about Plain's AI as this phone knows it: Allow, Not Now or Off, nil (not
    /// answered on the current card).
    public var aiChoice: Bool? {
        guard let consent, consent.provider == Self.autoProvider, consent.cardVersion == FixedChoices.teamConsentCardVersion else { return nil }
        return consent.yes
    }

    #if DEBUG
    /// `-PlainTeamAnswerDelay <seconds>`: the phone's answer waits this long, so a capture sees it
    /// arrive after the tap's own motion.
    @ObservationIgnored var debugAnswerDelay: Double = 0
    #endif

    /// Questions sent once more after Plain Team turned them back because this phone's yes had not
    /// arrived yet.
    @ObservationIgnored private var askedAgain: Set<UUID> = []

    @ObservationIgnored private let transport: any TeamChatTransport
    /// Shared by the app's chats (`MessagesServiceModel`).
    @ObservationIgnored private let cloudHealth: TeamCloudHealth
    @ObservationIgnored private var facts: TeamDeviceFacts
    /// The exact model a device card shows ("iPhone 17 Pro").
    @ObservationIgnored private let model: String
    @ObservationIgnored private let logURL: URL?
    /// The help log's one owner on this phone, and this chat's lease on the file: a delete ends the
    /// lease, so a write of this chat never brings an erased log back.
    @ObservationIgnored private let logStore: TeamLogStore
    @ObservationIgnored private var lease = 0
    public var logLease: Int { lease }
    @ObservationIgnored private var saveRevision = 0
    @ObservationIgnored private var decider: HelpDecider?
    @ObservationIgnored private let helpData: @Sendable () -> Data?
    @ObservationIgnored private var waiting: [String: CloudWait] = [:]
    @ObservationIgnored private var reportsToday: [Date] = []
    /// Which of `reportsToday` each report on its way holds, by outbox id: one that did not go gives
    /// back its own place.
    @ObservationIgnored private var reserved: [String: Date] = [:]
    @ObservationIgnored private var lastAssistCheck: Date?
    /// The first read of the trust and the offer: a question asked before it ends waits for it, at most
    /// `teamCloudAnswerWait`.
    @ObservationIgnored private var firstRefresh: Task<Void, Never>?
    /// Read in this run, by this chat or an earlier one.
    @ObservationIgnored private var offerKnown = false
    /// Questions waiting for `firstRefresh` (the dots show meanwhile).
    @ObservationIgnored private var refreshWaits = 0
    /// The one quiet try while the cloud is failing (`tryCloudQuietly`).
    @ObservationIgnored private var quietTry: String?
    /// The log on disk has been read: nothing is written before, so nothing is lost.
    @ObservationIgnored private var loaded: Task<Void, Never>?
    @ObservationIgnored private var isLoaded = false
    /// Deleted, or the account left: nothing is written or sent any more.
    @ObservationIgnored public private(set) var isClosed = false
    /// Moves on every consent change and at close: a question prepared under an older one is never
    /// queued (`stillWanted`).
    @ObservationIgnored private var consentGeneration = 0
    @ObservationIgnored private var lastTrustCheck: Date?
    /// Finished reads of the trust and the kill switch (tests).
    @ObservationIgnored private(set) var refreshes = 0
    /// The highest welcome notice shown on this device, and when (TeamChat+Log.swift).
    @ObservationIgnored public internal(set) var notice = 0
    @ObservationIgnored var noticeAt: Date?
    /// When this run asked Plain Team for the account's AI choice. A question waits for the answer, at
    /// most `teamConsentAskWait` from here.
    @ObservationIgnored private var choiceAskedAt: ContinuousClock.Instant?
    /// Plain Team said the account has not answered yet: a question shows the card at once.
    @ObservationIgnored private var accountUnanswered = false
    /// The epoch of the choice sent again because Plain Team said another: once each.
    @ObservationIgnored private var resentChoice: Int?

    /// - Parameters:
    ///   - helpData: the bundled help (`help.json`), read off the main thread.
    ///   - logURL: nil keeps the help log in memory (fixtures).
    ///   - logStore: the help log's one owner on this phone (`MessagesService.teamLog`).
    ///   - logAfter: ends when the service's calls on the log queued so far have run; the open waits for it.
    ///   - consent: the choice when there is no log to read it from (fixtures).
    ///   - model: the model a device card shows; this device's by default.
    public init(conversation: UUID, transport: any TeamChatTransport, facts: TeamDeviceFacts, logURL: URL?,
                logStore: TeamLogStore = TeamLogStore(), logAfter: Task<Void, Never>? = nil, entries: [TeamEntry] = [], consent: TeamConsent? = nil,
                model: String = TeamDeviceModels.current(), cloudHealth: TeamCloudHealth = TeamCloudHealth(),
                helpData: @escaping @Sendable () -> Data?) {
        self.conversation = conversation
        self.cloudHealth = cloudHealth
        self.transport = transport
        self.facts = facts
        self.model = model
        self.logURL = logURL
        self.logStore = logStore
        self.helpData = helpData
        self.entries = entries
        self.consent = consent
        transport.onAnswer = { [weak self] answer in self?.received(answer) }
        // Known before the first frame, so nothing pops in.
        if let trusted = transport.trustNow() {
            isTrusted = trusted
            trustKnown = true
        }
        if let offer = transport.cachedOffer() {
            provider = isTrusted ? offer?.provider : nil
            offerKnown = true
        }
        // The account's turn now, not when the open runs: a chat made before a sign-out never opens the
        // next account's log.
        let account = logStore.account
        loaded = Task { await self.start(account: account, after: logAfter) }
    }

    private func start(account: Int, after: Task<Void, Never>?) async {
        let data = helpData
        // Through the log's owner: nothing while an erase is owed, so a deleted log never returns.
        var stored: Data?
        if let logURL {
            // The service's calls on the log queued before this chat was made (a delete's, a sign-out's) run
            // first, or this open would lose its lease to them.
            await after?.value
            if Task.isCancelled { return }
            (stored, lease) = await logStore.open(logURL, account: account)
            // Closed while the open waited.
            if Task.isCancelled { return }
            // Refused: the account left, or the help chat was deleted, after this chat was made. It ends with
            // nothing saved, also what was asked while the open waited; the next chat starts on what is left.
            if lease == 0 {
                if !isClosed { close() }
                return
            }
        }
        let (log, decider) = await Task.detached(priority: .userInitiated) { [stored] () -> (TeamLogFile?, HelpDecider?) in
            let log = stored.flatMap { try? JSONDecoder().decode(TeamLogFile.self, from: $0) }
            let bundle = data().flatMap(HelpBundle.decode)
            return (log, bundle.map(HelpDecider.init))
        }.value
        guard !isClosed else { return }
        self.decider = decider
        if let log {
            // What was asked while the log was read comes after it. An older build's consent card is dropped;
            // the questions it held are owed, and are answered below.
            entries = log.entries.filter { $0.consent == nil } + entries
            dropOldEvidence()
            // A word from Plain Team that came while the log was read meets the stored choice: the newer one
            // stands.
            let heard = consent
            consent = Self.merged(heard, log.consent)
            if let choice = aiChoice { foldLines(to: choice) }
            if let heard, let consent, consent.yes != heard.yes, consent.unsent == true { sendChoiceAgain(consent) }
            reportsToday = log.reports
            reserved = log.reserved ?? [:]
            mergeNotice(log)
        }
        isLoaded = true
        // Never for a chat started again after a delete (its welcome came once) or while blocked (nothing
        // comes).
        if entries.isEmpty, expectsWelcome, !transport.isBlocked() {
            awaitsWelcome = true
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(FixedChoices.teamWelcomeWait))
                self?.awaitsWelcome = false
            }
        }
        // A notice shown while the log was read is kept with it.
        if !entries.isEmpty || notice > (log?.notice ?? 0) { save() }
        // A question asked before the first check ends waits for it (`waitForFirstRefresh`).
        firstRefresh = Task { await self.refresh(force: true) }
        // Questions the app ended before answering: answered from the phone now. Those on an open AI card
        // keep waiting for the person's choice.
        let onOpenCard = Set(entries.flatMap { $0.aiCard?.answer == nil ? $0.aiCard?.held ?? [] : [] })
        if !onOpenCard.isEmpty {
            // An open card whose choice became known while the log was read: it settles, and its questions go
            // the chosen way.
            await waitForFirstRefresh()
            if let choice = aiChoice, !isClosed { choose(choice, epoch: consent?.epoch ?? 0, send: false) }
        }
        if let log, log.entries.contains(where: { $0.owed == true && $0.role == .me && !onOpenCard.contains($0.id) }) {
            // The trust first, so a trusted chat never settles them as "can't reach".
            await waitForFirstRefresh()
            for owed in log.entries where owed.owed == true && owed.role == .me && !onOpenCard.contains(owed.id) {
                guard !isClosed, entries.contains(where: { $0.id == owed.id && $0.owed == true }) else { continue }
                let decision = await decide(owed.text)
                let lang = HelpText.language(of: owed.text)
                // The way the account's choice says. After Allow the question may have gone already, and offline
                // nothing can go: the phone's line.
                let local: Bool = switch decision {
                case .safety, .passOn: true
                default: false
                }
                let online = !transport.isOffline() && !transport.isBlocked()
                if !local, isTrusted, online, aiChoice == nil { await waitForAccountChoice() }
                guard !isClosed, entries.contains(where: { $0.id == owed.id && $0.owed == true }) else { continue }
                if !local, isTrusted, online, aiChoice != true {
                    if aiChoice == false { answerAutomatically(owed.text, decision: decision, lang: lang, asker: owed.id) } else { hold(owed.id, lang: lang) }
                } else {
                    answerLocally(owed.text, decision: decision, lang: lang, asker: owed.id)
                }
            }
        }
    }

    /// Queues a body that needs no answer, if the chat is still open.
    func sendNow(_ body: Data) async throws -> String {
        try await transport.send(body, clientID: nil, stillWanted: { [weak self] in self.map { !$0.isClosed } ?? false })
    }

    /// Reads Plain Team's trust again, at most every two seconds: a key change while the chat is open
    /// takes its cards and bylines away.
    public func recheckTrust() async -> Bool {
        // A read on its way: every caller waits for its answer, never the one from before it.
        if let trustRead { return await trustRead.value }
        if let lastTrustCheck, Date().timeIntervalSince(lastTrustCheck) < 2 { return isTrusted }
        return await readTrust()
    }

    private func readTrust() async -> Bool {
        if let trustRead { return await trustRead.value }
        let read = Task { await transport.isTrusted() }
        trustRead = read
        let trusted = await read.value
        trustRead = nil
        lastTrustCheck = Date()
        if trusted != isTrusted { isTrusted = trusted }
        if !trustKnown { trustKnown = true }
        if !trusted { answersWithAI = false }
        return trusted
    }

    @ObservationIgnored private var trustRead: Task<Bool, Never>?

    /// Reads the trust and the kill switch again (the switch at most hourly) and settles reports sent
    /// earlier.
    public func refresh(force: Bool = false) async {
        guard !isClosed else { return }
        // A fresh read, not the 2 s memory.
        lastTrustCheck = nil
        _ = await readTrust()
        if force || lastAssistCheck.map({ Date().timeIntervalSince($0) >= FixedChoices.teamAssistCheckInterval }) ?? true {
            lastAssistCheck = Date()
            // The app never names the provider: every question goes as `autoProvider` whatever this says.
            let offer = await transport.assistOffer()
            provider = offer?.provider
            offerKnown = true
        }
        answersWithAI = aiAnswersOn
        askAccountChoiceIfNeeded()
        showAllowedLineIfNeeded()
        refreshes += 1
        if entries.contains(where: { $0.reportState == .sending }) { Task { await followReports() } }
    }

    public func update(facts: TeamDeviceFacts) { self.facts = facts }

    // MARK: Asking

    /// The answer shows at once from the help on the phone, or after the cloud's (at most
    /// `teamCloudAnswerWait`).
    public func ask(_ raw: String) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !isClosed else { return }
        let interval = Signposts.signposter.beginInterval(Signposts.teamAnswer)
        var asked = TeamEntry(role: .me, text: text)
        asked.owed = true
        let asker = asked.id
        append(asked)
        Task {
            await loaded?.value
            // Offline or blocked: no wait. Danger and "tell the team" are answered on the phone and never go
            // to a provider. Everything else goes the way chosen on the AI card; with no choice yet, the
            // question waits on the card. Asked before the trust is known, it waits for it.
            let offline = transport.isOffline() || transport.isBlocked()
            let decision = await decide(text)
            let lang = HelpText.language(of: text)
            let local: Bool = switch decision {
            case .safety, .passOn: true
            default: false
            }
            if !local, !offline { await waitForFirstRefresh() }
            markLoggable(asker)
            // The phone's own lines.
            guard !local, isTrusted, !transport.isBlocked() else {
                answerLocally(text, decision: decision, lang: lang, asker: asker)
                Signposts.signposter.endInterval(Signposts.teamAnswer, interval, "1")
                return
            }
            // A device that does not know the account's choice yet waits briefly for Plain Team's word.
            if aiChoice == nil, !offline { await waitForAccountChoice() }
            switch aiChoice {
            case true?:
                if !entries.contains(where: { $0.aiCard != nil }) { appendChoiceLine(true, lang: lang) }
                await askCloud(
                    text, decision: decision, lang: lang, provider: Self.autoProvider, epoch: consent?.epoch ?? 0, interval: interval, asker: asker
                )
            case false?:
                #if DEBUG
                if debugAnswerDelay > 0 { try? await Task.sleep(for: .seconds(debugAnswerDelay)) }
                #endif
                // Declined on another device or before a reinstall: the folded line comes first, so Allow stays
                // one tap away.
                if !entries.contains(where: { $0.aiCard != nil }) { appendChoiceLine(false, lang: lang) }
                answerAutomatically(text, decision: decision, lang: lang, asker: asker)
                Signposts.signposter.endInterval(Signposts.teamAnswer, interval, "1")
            case nil:
                hold(asker, lang: lang)
                Signposts.signposter.endInterval(Signposts.teamAnswer, interval, "consent")
            }
        }
    }

    /// Waits until the trust is known, at most `teamCloudAnswerWait`, with the typing dots meanwhile.
    private func waitForFirstRefresh() async {
        // Only the trust matters: every question goes to the AI whatever the offer says.
        guard !trustKnown, let firstRefresh else { return }
        refreshWaits += 1
        updateWriting()
        // Whichever comes first, the refresh or the wait's end.
        let once = Once()
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            let timer = Task { @MainActor in
                try? await Task.sleep(for: FixedChoices.teamCloudAnswerWait)
                once.run { done.resume() }
            }
            Task { @MainActor in
                await firstRefresh.value
                timer.cancel()
                once.run { done.resume() }
            }
        }
        refreshWaits -= 1
        updateWriting()
    }

    private func updateWriting() {
        let writing = !waiting.isEmpty || refreshWaits > 0
        if isWriting != writing { isWriting = writing }
    }

    @MainActor private final class Once {
        private var ran = false
        func run(_ body: () -> Void) {
            guard !ran else { return }
            ran = true
            body()
        }
    }

    private func decide(_ text: String) async -> HelpDecision {
        guard let decider else { return .notSure }
        return await Task.detached(priority: .userInitiated) { decider.decide(text) }.value
    }

    /// The phone never knows which company answers; the bot answers with its own, only under the
    /// account's yes.
    static let autoProvider = "auto"

    /// What this build can show besides answers: the device card, and the AI card (without a yes, the
    /// bot answers with the account's choice instead of the AI's answer). It takes a no after a yes,
    /// too.
    static let capabilities = [TeamAnswer.deviceCardCapability, TeamAnswer.consentCardCapability, TeamAnswer.consentOffCapability]

    /// Questions go to Plain's AI now. Read live.
    var aiAnswersOn: Bool { isTrusted && !transport.isBlocked() && aiChoice == true }

    // MARK: Plain's AI: the card and the choice (team-ai-consent, 2026-12-20)

    private func askAccountChoiceIfNeeded() {
        // Once per run, whatever this phone knows: Plain Team's record is the account's, and its answer
        // sets right a choice this phone could not send or a change it missed. A failed ask is asked again
        // at the next refresh or question.
        guard choiceAskedAt == nil, isTrusted, !transport.isBlocked(), !transport.isOffline(), !isClosed else { return }
        choiceAskedAt = .now
        let body = TeamBodies.consent(provider: Self.autoProvider, cardVersion: FixedChoices.teamConsentCardVersion, state: .ask, epoch: 0)
        Task {
            if (try? await sendNow(body)) == nil { choiceAskedAt = nil }
        }
    }

    /// Waits for Plain Team's word on the account's choice, at most `teamConsentAskWait` from the ask,
    /// with the typing dots. Returns at once when the choice is known, there is none, or no ask is on
    /// its way.
    private func waitForAccountChoice() async {
        askAccountChoiceIfNeeded()
        guard let asked = choiceAskedAt, !accountUnanswered else { return }
        let end = asked.advanced(by: FixedChoices.teamConsentAskWait)
        guard ContinuousClock.now < end else { return }
        refreshWaits += 1
        updateWriting()
        while aiChoice == nil, !accountUnanswered, !isClosed, ContinuousClock.now < end {
            try? await Task.sleep(for: .milliseconds(100))
        }
        refreshWaits -= 1
        updateWriting()
    }

    /// The question of entry `asker` waits on the open AI card, or a new one under it: never two open
    /// cards.
    private func hold(_ asker: UUID, lang: String) {
        guard !isClosed else { return }
        if let open = entries.lastIndex(where: { $0.aiCard != nil && $0.aiCard?.answer == nil }) {
            entries[open].aiCard?.held.append(asker)
            save()
            return
        }
        var card = TeamEntry(role: .assistant, text: "", aiCard: TeamAICard(lang: lang == "es" ? "es" : "en", held: [asker]))
        card.status = true
        append(card)
    }

    /// The choice is kept on this phone and goes to Plain Team for every device of the account; the
    /// questions that waited go the chosen way, in order.
    public func answerAICard(_ yes: Bool, entry id: UUID) {
        guard !isClosed, let index = entries.firstIndex(where: { $0.id == id }), entries[index].aiCard?.answer == nil else { return }
        choose(yes, epoch: nextEpoch(), send: true)
    }

    /// A tap on the folded line opens the same card in place. Until the person picks, the choice they
    /// made stands.
    public func reopenAICard(entry id: UUID) {
        guard !isClosed, let index = entries.firstIndex(where: { $0.id == id }), entries[index].aiCard?.answer != nil else { return }
        entries[index].aiCard?.answer = nil
        entries[index].aiCard?.held = []
        save()
    }

    /// Newer than any epoch on this device and, being the time, than any other device's: the newest
    /// choice wins everywhere.
    private func nextEpoch() -> Int {
        max(Int(Date().timeIntervalSince1970 * 1000), (consent?.epoch ?? 0) + 1)
    }

    /// Records a choice, settles every open card with it, and answers what waited on them.
    /// - Parameters:
    ///   - send: this device's own choice (false: Plain Team told it).
    ///   - told: the epoch of the yes Plain Team told.
    private func choose(_ yes: Bool, epoch: Int, send: Bool, told: Int? = nil) {
        let after = told ?? (aiChoice == false ? consent?.epoch : consent?.after)
        let unsent = send ? true : yes == aiChoice ? consent?.unsent : nil
        consent = TeamConsent(
            provider: Self.autoProvider, yes: yes, cardVersion: FixedChoices.teamConsentCardVersion, epoch: epoch, after: after, unsent: unsent
        )
        let choice = consent
        consentGeneration += 1
        answersWithAI = aiAnswersOn
        var held: [UUID] = []
        for i in entries.indices where entries[i].aiCard != nil && entries[i].aiCard?.answer == nil {
            held += entries[i].aiCard?.held ?? []
            entries[i].aiCard?.answer = yes ? .yes : .no
        }
        foldLines(to: yes)
        save()
        // Answers still awaited from the AI end now with the phone's own.
        if !yes { for id in Array(waiting.keys) { giveUp(id, automatic: true) } }
        guard send || !held.isEmpty else { return }
        // The choice is queued before the questions it lets through, in one task, so Plain Team reads it
        // first.
        Task {
            if send, let choice { await sendChoice(choice) }
            for asker in held {
                guard !isClosed, let question = entries.first(where: { $0.id == asker }), question.owed == true else { continue }
                let interval = Signposts.signposter.beginInterval(Signposts.teamAnswer)
                let decision = await decide(question.text)
                let lang = HelpText.language(of: question.text)
                if yes, aiAnswersOn {
                    await askCloud(
                        question.text, decision: decision, lang: lang, provider: Self.autoProvider, epoch: consent?.epoch ?? 0,
                        interval: interval, asker: asker
                    )
                } else {
                    answerAutomatically(question.text, decision: decision, lang: lang, asker: asker)
                    Signposts.signposter.endInterval(Signposts.teamAnswer, interval, "1")
                }
            }
        }
    }

    private func foldLines(to yes: Bool) {
        let answer: TeamAICard.Answer = yes ? .yes : .no
        for i in entries.indices where entries[i].aiCard?.answer != nil && entries[i].aiCard?.answer != answer { entries[i].aiCard?.answer = answer }
    }

    /// A failed send goes again at Plain Team's next word (each run asks for one).
    private func sendChoice(_ choice: TeamConsent) async {
        let body = TeamBodies.consent(provider: Self.autoProvider, cardVersion: FixedChoices.teamConsentCardVersion,
                                      state: choice.yes ? .yes : .no, epoch: max(choice.epoch, 1), after: choice.after ?? 0)
        guard (try? await sendNow(body)) != nil else {
            resentChoice = nil
            return
        }
        guard consent?.epoch == choice.epoch, consent?.yes == choice.yes, consent?.unsent != nil else { return }
        consent?.unsent = nil
        save()
    }

    /// The folded line alone, for an account that chose with no card here.
    private func appendChoiceLine(_ yes: Bool, lang: String) {
        var line = TeamEntry(role: .assistant, text: "", aiCard: TeamAICard(lang: lang == "es" ? "es" : "en", answer: yes ? .yes : .no, held: []))
        line.status = true
        append(line)
    }

    /// Someone who allowed with no card here (another phone, a reinstall) needs the line to turn it off
    /// with.
    private func showAllowedLineIfNeeded() {
        guard isLoaded, !isClosed, aiAnswersOn, !entries.isEmpty, !entries.contains(where: { $0.aiCard != nil }) else { return }
        appendChoiceLine(true, lang: entries.last { $0.role == .me }.map { HelpText.language(of: $0.text) } ?? facts.lang)
    }

    /// The newer of the choice Plain Team sent in this run and the stored one, and a no when they are
    /// as old. A stored yes that did not know of the no Plain Team tells does not stand against it. One
    /// from an older card is no choice.
    static func merged(_ live: TeamConsent?, _ stored: TeamConsent?) -> TeamConsent? {
        guard let live, let stored else { return live ?? stored }
        guard stored.provider == autoProvider, stored.cardVersion == FixedChoices.teamConsentCardVersion else { return live }
        if stored.unsent == true, !stored.yes { return stored }
        if stored.yes, !live.yes { return (stored.after ?? 0) >= live.epoch ? stored : live }
        return stored.epoch > live.epoch || (stored.epoch == live.epoch && !stored.yes) ? stored : live
    }

    /// Plain Team's word about the account's choice (`team_a` of kind `consent`): the answer to this
    /// device's ask, a change on another device, or the answer to a question asked under a yes the
    /// account no longer has.
    private func receivedChoice(_ answer: TeamAnswer) {
        guard !isClosed else { return }
        let epoch = answer.epoch ?? 0
        switch answer.text {
        case "yes":
            // This phone's no is newer: it stands, and goes again when it was never queued.
            if aiChoice == false, let consent, consent.unsent == true || consent.epoch >= epoch {
                if consent.unsent == true { sendChoiceAgain(consent) }
            } else if aiChoice != true {
                choose(true, epoch: max(epoch, consent?.epoch ?? 0), send: false, told: epoch)
            } else {
                heardAgain(epoch)
            }
        case "no":
            // A no from any device counts here too, unless this phone's Allow came after it: that Allow has
            // not reached Plain Team, and goes again.
            if aiChoice == true, let consent, epoch > 0, (consent.after ?? 0) >= epoch {
                sendChoiceAgain(consent)
            } else if aiChoice != false {
                choose(false, epoch: epoch, send: false)
            } else {
                heardAgain(epoch)
            }
        default:
            // "none": this phone's own choice never reached Plain Team, and goes again. With none here either,
            // a question shows the card at once.
            if aiChoice != nil, let consent {
                Task { await sendChoice(consent) }
            } else {
                accountUnanswered = true
            }
        }
        showAllowedLineIfNeeded()
        // A question turned back for want of a yes goes the way the account's choice now says, never
        // unanswered.
        guard let wait = waiting.removeValue(forKey: answer.inReplyTo) else { return }
        wait.deadline.cancel()
        updateWriting()
        Signposts.signposter.endInterval(wait.signpost, wait.interval, "consent")
        guard let asker = wait.asker else { return }
        switch aiChoice {
        case true?:
            // This phone's yes had not reached Plain Team (it goes again above, first): the question goes once
            // more; a second turn-back gets the phone's line.
            if askedAgain.insert(asker).inserted {
                Task {
                    let interval = Signposts.signposter.beginInterval(Signposts.teamAnswer)
                    let decision = await decide(wait.question)
                    await askCloud(
                        wait.question, decision: decision, lang: HelpText.language(of: wait.question), provider: Self.autoProvider,
                        epoch: consent?.epoch ?? 0, interval: interval, asker: asker
                    )
                }
            } else {
                settle(asker)
                append(wait.fallback)
            }
        case false?:
            Task {
                let decision = await decide(wait.question)
                answerAutomatically(wait.question, decision: decision, lang: HelpText.language(of: wait.question), asker: asker)
            }
        case nil:
            hold(asker, lang: HelpText.language(of: wait.question))
        }
    }

    /// Plain Team repeated the choice this phone knows: its record may be the newer one, and the next
    /// choice has to come after it.
    private func heardAgain(_ epoch: Int) {
        guard var heard = consent, epoch >= heard.epoch else { return }
        heard.epoch = epoch
        heard.unsent = nil
        if heard.yes { heard.after = max(epoch, heard.after ?? 0) }
        guard heard != consent else { return }
        consent = heard
        save()
    }

    /// Once for each choice, so two sides that disagree never go back and forth.
    private func sendChoiceAgain(_ choice: TeamConsent) {
        guard resentChoice != choice.epoch else { return }
        resentChoice = choice.epoch
        Task {
            // A newer choice was made.
            guard consent?.epoch == choice.epoch, consent?.yes == choice.yes else { return }
            await sendChoice(choice)
        }
    }

    /// Plain Team's automatic answer from the help on the phone (after Not Now): an article and its
    /// place, "might be" or "which one?", or "not sure" with Send to the Team. Never a dead end.
    private func automaticEntry(for text: String, decision: HelpDecision, lang: String) -> TeamEntry {
        func places(_ a: HelpArticle?) -> [String] { a?.helpPlace.map { [$0.id] } ?? [] }
        let report = reportDraft(for: text, lang: lang)
        switch decision {
        case .safety, .passOn:
            return localEntry(for: text, decision: decision, lang: lang)
        case .smalltalk(let key):
            return TeamEntry(role: .assistant, text: line(key.withAIAnswers(false), lang))
        case .answer(let i):
            let a = article(i)
            return TeamEntry(role: .assistant, text: a?.wholeAnswer(in: lang) ?? line(.notSure, lang), places: places(a), report: a == nil ? report : nil)
        case .mightBe(let i):
            let a = article(i)
            return TeamEntry(role: .assistant, text: line(.mightBe, lang) + " " + (a?.wholeAnswer(in: lang) ?? ""), places: places(a))
        case .clarify(let i, let j):
            let a = article(i), b = article(j)
            let question = (decider?.bundle.lines[lang]?["which"] ?? decider?.bundle.lines["en"]?["which"] ?? "{a}, or {b}?")
                .replacingOccurrences(of: "{a}", with: a?.title(in: lang) ?? "")
                .replacingOccurrences(of: "{b}", with: b?.title(in: lang) ?? "")
            return TeamEntry(role: .assistant, text: question, places: places(a) + places(b))
        case .problemArticle(let i):
            let a = article(i)
            return TeamEntry(
                role: .assistant, text: (a?.wholeAnswer(in: lang) ?? "") + " " + line(.stillWrong, lang), places: places(a), report: report
            )
        case .problem:
            return TeamEntry(role: .assistant, text: line(.sorry, lang), report: report)
        case .notSure:
            return TeamEntry(role: .assistant, text: line(.notSure, lang), report: report)
        }
    }

    private func answerAutomatically(_ text: String, decision: HelpDecision, lang: String, asker: UUID?) {
        guard !isClosed else { return }
        settle(asker)
        let answer = automaticEntry(for: text, decision: decision, lang: lang)
        logShown(answer, for: asker, asked: nil)
        append(answer)
    }

    private func line(_ key: HelpLine, _ lang: String) -> String {
        decider?.bundle.line(key, lang: lang) ?? key.fallback
    }

    private func isUnavailableLine(_ text: String) -> Bool {
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if words == HelpLine.unavailable.fallback { return true }
        return decider?.bundle.lines.values.contains { $0[HelpLine.unavailable.rawValue] == words } ?? false
    }

    private func article(_ index: Int) -> HelpArticle? {
        guard let decider, decider.bundle.articles.indices.contains(index) else { return nil }
        return decider.bundle.articles[index]
    }

    private func reportDraft(for text: String, lang: String) -> TeamReportDraft {
        var facts = facts
        facts.lang = lang
        return TeamReportDraft(subject: TeamReportDraft.subject(from: text), words: text, facts: facts)
    }

    /// The phone's own line: danger, "tell the team"'s card, or, when Plain Team's AI cannot answer,
    /// the unavailable line with Send to the Team.
    func localEntry(for text: String, decision: HelpDecision, lang: String) -> TeamEntry {
        if case .safety = decision { return TeamEntry(role: .assistant, text: line(.safety, lang)) }
        // Nothing that cannot work is offered. Not trusted: the chat's changed-key notice says why.
        // Blocked: the line says how to send it.
        if !isTrusted || transport.isBlocked() {
            var entry = TeamEntry(role: .assistant, text: line(transport.isBlocked() ? .blocked : .cantReach, lang))
            if transport.isBlocked() { entry.status = true }
            return entry
        }
        switch decision {
        case .passOn:
            return TeamEntry(role: .assistant, text: line(.passOn, lang), report: reportDraft(for: text, lang: lang))
        default:
            var entry = TeamEntry(role: .assistant, text: line(.unavailable, lang), report: reportDraft(for: text, lang: lang))
            entry.status = true
            return entry
        }
    }

    /// - Parameter asked: the cloud question's id when the question went to Plain Team first.
    private func answerLocally(_ text: String, decision: HelpDecision, lang: String, asker: UUID?, asked: String? = nil) {
        settle(asker)
        let answer = localEntry(for: text, decision: decision, lang: lang)
        // Logged before it is appended: an append at the log's cap may trim the question.
        logShown(answer, for: asker, asked: asked)
        append(answer)
    }

    private func settle(_ asker: UUID?) {
        guard let asker, let i = entries.firstIndex(where: { $0.id == asker }) else { return }
        entries[i].owed = nil
    }

    /// - Parameter until: when the phone answers instead; `teamCloudAnswerWait` from now when nil.
    private func askCloud(
        _ text: String, decision: HelpDecision, lang: String, provider: String, epoch: Int, interval: OSSignpostIntervalState,
        until: ContinuousClock.Instant? = nil, asker: UUID?
    ) async {
        let fallback = localEntry(for: text, decision: decision, lang: lang)
        // Withdrawn or closed meanwhile.
        guard !isClosed, aiAnswersOn else {
            settle(asker)
            append(fallback)
            logShown(fallback, for: asker, asked: nil)
            Signposts.signposter.endInterval(Signposts.teamAnswer, interval, "1")
            return
        }
        // Never queued for later: an answer after the network comes back is of no use. The phone's answer
        // now, no dots.
        if transport.isOffline() || cloudHealth.isFailing() {
            settle(asker)
            append(fallback)
            logShown(fallback, for: asker, asked: nil)
            Signposts.signposter.endInterval(Signposts.teamAnswer, interval, "1")
            // Failing, online: the same question goes once more, quietly, to learn when the cloud works again.
            // Its answer is never shown: two answers under one question confuse.
            if !transport.isOffline() { await tryCloudQuietly(text, lang: lang, provider: provider, epoch: epoch) }
            return
        }
        let id = UUID().uuidString.lowercased()
        let generation = consentGeneration
        // Preparing and queueing the question count against the deadline.
        isWriting = true
        let end = until ?? ContinuousClock.now.advanced(by: FixedChoices.teamCloudAnswerWait)
        let deadline = Task { [weak self] in
            try? await Task.sleep(until: end, clock: .continuous)
            guard !Task.isCancelled, let self else { return }
            // No answer in time: the phone's answer, with no error line. A later answer to this id is dropped.
            if self.waiting[id] != nil { self.cloudHealth.noteFailure() }
            self.giveUp(id)
        }
        waiting[id] = CloudWait(question: text, asker: asker, fallback: fallback, epoch: epoch, deadline: deadline, interval: interval)
        let expires = Int(Date().timeIntervalSince1970 + FixedChoices.teamQuestionLifetime)
        // This build shows the device card: Plain Team may ask for the details.
        let body = TeamBodies.question(
            id: id, text: text, build: facts.build, lang: lang, provider: provider, epoch: epoch, expires: expires,
            max: FixedChoices.teamQuestionMaxScalars, log: isLogged(asker), can: Self.capabilities
        )
        let sent = try? await transport.send(body, clientID: nil, stillWanted: { [weak self] in
            guard let self else { return false }
            return !self.isClosed && self.consentGeneration == generation && self.waiting[id] != nil && !self.transport.isBlocked()
        })
        // Not queued: the phone's answer now.
        if sent == nil { giveUp(id) }
    }

    private func tryCloudQuietly(_ text: String, lang: String, provider: String, epoch: Int) async {
        guard quietTry == nil else { return }
        let id = UUID().uuidString.lowercased()
        let generation = consentGeneration
        quietTry = id
        let expires = Int(Date().timeIntervalSince1970 + FixedChoices.teamQuestionLifetime)
        let body = TeamBodies.question(
            id: id, text: text, build: facts.build, lang: lang, provider: provider, epoch: epoch, expires: expires,
            max: FixedChoices.teamQuestionMaxScalars, log: false, can: [TeamAnswer.consentCardCapability, TeamAnswer.consentOffCapability]
        )
        let sent = try? await transport.send(body, clientID: nil, stillWanted: { [weak self] in
            self.map { !$0.isClosed && $0.consentGeneration == generation } ?? false
        })
        guard sent != nil else {
            quietTry = nil
            return
        }
        try? await Task.sleep(for: FixedChoices.teamCloudAnswerWait)
        if quietTry == id {
            quietTry = nil
            cloudHealth.noteFailure()
        }
    }

    /// - Parameter automatic: Plain's AI was switched off meanwhile: Plain Team's automatic answer.
    private func giveUp(_ id: String, automatic: Bool = false) {
        guard let wait = waiting.removeValue(forKey: id) else { return }
        wait.deadline.cancel()
        updateWriting()
        if automatic {
            Signposts.signposter.endInterval(wait.signpost, wait.interval, "1")
            Task {
                let decision = await decide(wait.question)
                answerAutomatically(wait.question, decision: decision, lang: HelpText.language(of: wait.question), asker: wait.asker)
            }
            return
        }
        // Dated when it shows: entries that came during the wait stay before it.
        var fallback = wait.fallback
        fallback.date = Date()
        settle(wait.asker)
        logShown(fallback, for: wait.asker, asked: id)
        append(fallback)
        Signposts.signposter.endInterval(wait.signpost, wait.interval, "1")
    }

    private func received(_ answer: TeamAnswer) {
        if answer.kind == TeamAnswer.consentKind { return receivedChoice(answer) }
        // The quiet try's answer: the cloud works again; nothing shows.
        if answer.inReplyTo == quietTry {
            quietTry = nil
            cloudHealth.noteSuccess()
            return
        }
        // Only an answer to a question this device asked and still waits for.
        guard let wait = waiting[answer.inReplyTo] else { return }
        // Blocked or untrusted since it was asked.
        guard !isClosed, aiAnswersOn else { return giveUp(answer.inReplyTo) }
        // A device ask comes only for a question, never right after a choice.
        if answer.kind == TeamAnswer.deviceKind, wait.afterDevice || answer.reason == nil { return giveUp(answer.inReplyTo) }
        waiting[answer.inReplyTo] = nil
        wait.deadline.cancel()
        cloudHealth.noteSuccess()
        updateWriting()
        if answer.kind == TeamAnswer.deviceKind, let reason = answer.reason {
            // The card's words are the app's own fixed line for the reason, never the server's text; its rows
            // are fixed now, and are exactly what Share sends.
            let lang = HelpText.language(of: wait.question)
            let card = TeamDeviceCard(
                questionID: answer.inReplyTo, question: wait.question, reason: reason, details: deviceDetails(lang: lang), asker: wait.asker
            )
            settle(wait.asker)
            append(TeamEntry(role: .assistant, text: TeamWording.deviceAsk(reason, lang: lang), layer: 2, device: card))
            Signposts.signposter.endInterval(wait.signpost, wait.interval, "device")
            return
        }
        let place = answer.place.flatMap(HelpPlace.init(id:)).map { [$0.id] } ?? []
        let report = answer.offer == "report" || answer.kind == "report"
            ? reportDraft(for: wait.question, lang: HelpText.language(of: wait.question)) : nil
        settle(wait.asker)
        var shown = TeamEntry(role: .assistant, text: answer.text, places: place, report: report, layer: 2, ai: answer.ai)
        if !answer.ai, isUnavailableLine(answer.text) { shown.status = true }
        shown.evidence = answer.evidence
        // Only an answer that is shown goes to Plain Team for Abe (docs/privacy.md, "the answer shown").
        // Read before the append, which may trim the question at the log's cap.
        logShown(shown, for: wait.asker, asked: answer.inReplyTo)
        append(shown)
        Signposts.signposter.endInterval(wait.signpost, wait.interval, "2")
    }

    // MARK: Device details (docs/research/team-assistant-next.md §2)

    /// What a device card shows and Share sends.
    func deviceDetails(lang: String) -> TeamDeviceDetails {
        TeamDeviceDetails(version: facts.version, build: facts.build, ios: facts.ios, model: model, device: facts.device, lang: lang == "es" ? "es" : "en")
    }

    /// Share sends exactly the rows the card shows; Not Now sends only the choice. Either way the card
    /// folds, and its question gets one more answer from the cloud, or the phone's after the wait.
    public func answerDevice(_ share: Bool, entry id: UUID) {
        guard !isClosed, let index = entries.firstIndex(where: { $0.id == id }), var card = entries[index].device, card.choice == nil else { return }
        let interval = Signposts.signposter.beginInterval(Signposts.teamDevice)
        // Cloud answers stopped since the ask, or no network now: nothing goes, so the card says Not
        // shared and the phone answers.
        guard aiAnswersOn, !transport.isOffline() else {
            card.choice = .declined
            entries[index].device = card
            save()
            Task {
                let decision = await decide(card.question)
                // The answer shown joins what Plain Team kept of the question (its cloud id).
                answerLocally(card.question, decision: decision, lang: card.details.lang, asker: card.asker, asked: card.questionID)
                Signposts.signposter.endInterval(Signposts.teamDevice, interval, "1")
            }
            return
        }
        card.choice = share ? .shared : .declined
        entries[index].device = card
        save()
        let qid = card.questionID
        let epoch = consent?.epoch ?? 0
        let generation = consentGeneration
        isWriting = true
        let end = ContinuousClock.now.advanced(by: FixedChoices.teamCloudAnswerWait)
        Task {
            let decision = await decide(card.question)
            let fallback = localEntry(for: card.question, decision: decision, lang: card.details.lang)
            guard !isClosed, waiting[qid] == nil else {
                Signposts.signposter.endInterval(Signposts.teamDevice, interval, "closed")
                return
            }
            let deadline = Task { [weak self] in
                try? await Task.sleep(until: end, clock: .continuous)
                guard !Task.isCancelled, let self else { return }
                if self.waiting[qid] != nil { self.cloudHealth.noteFailure() }
                self.giveUp(qid)
            }
            waiting[qid] = CloudWait(
                question: card.question, asker: card.asker, fallback: fallback, epoch: epoch, deadline: deadline, interval: interval,
                signpost: Signposts.teamDevice, afterDevice: true
            )
            let body = share ? TeamBodies.device(card.details, inReplyTo: qid) : TeamBodies.deviceDeclined(inReplyTo: qid)
            let sent = try? await transport.send(body, clientID: nil, stillWanted: { [weak self] in
                guard let self else { return false }
                return !self.isClosed && self.consentGeneration == generation && self.waiting[qid] != nil && !self.transport.isBlocked()
            })
            if sent == nil { giveUp(qid) }
        }
    }

    // MARK: Reports (§9)

    /// Any report reached Abe (`true`) or did not go (`false`), whichever screen sent it (tests). A
    /// screen's own feedback is `sendReport`'s `settled`.
    @ObservationIgnored var onReportSettled: ((Bool) -> Void)?
    /// Each report's own feedback, by outbox id.
    @ObservationIgnored private var settledActions: [String: (Bool) -> Void] = [:]

    /// Each report's `team.report.send` interval, by outbox id.
    @ObservationIgnored private var reportIntervals: [String: OSSignpostIntervalState] = [:]

    var reportsAwaitingFeedback: Int { settledActions.count }

    private func reportSettled(_ client: String, _ taken: Bool) {
        endReportInterval(client, taken ? "sent" : "failed")
        settledActions.removeValue(forKey: client)?(taken)
        onReportSettled?(taken)
    }

    private func endReportInterval(_ client: String, _ outcome: String) {
        guard let interval = reportIntervals.removeValue(forKey: client) else { return }
        Signposts.signposter.endInterval(Signposts.teamReportSend, interval, "\(outcome, privacy: .public)")
    }

    /// Sends a report card with the subject and words as they are now; everything else goes as the card showed it.
    /// - Returns: whether the report went on its way (false: refused here). How it ends comes later, in `settled`.
    @discardableResult
    public func sendReport(entry id: UUID, subject: String, words: String, settled: ((Bool) -> Void)? = nil) -> Bool {
        #if DEBUG
        DebugTouchLog.note("report send asked state=\(entries.first { $0.id == id }?.reportState?.rawValue ?? "none") trusted=\(isTrusted)")
        #endif
        guard !isClosed, let index = entries.firstIndex(where: { $0.id == id }), var draft = entries[index].report,
              entries[index].reportState == .ready else { return false }
        let lang = draft.facts?.lang ?? HelpText.language(of: words)
        guard isTrusted else {
            append(TeamEntry(role: .assistant, text: line(.cantReach, lang)))
            return false
        }
        let dayAgo = Date().addingTimeInterval(-86400)
        reportsToday = reportsToday.filter { $0 > dayAgo }
        reserved = reserved.filter { $0.value > dayAgo }
        guard reportsToday.count < 5 else {
            append(TeamEntry(role: .assistant, text: line(.tooMany, lang)))
            return false
        }
        let newSubject = subject.trimmingCharacters(in: .whitespacesAndNewlines)
        let newWords = words.trimmingCharacters(in: .whitespacesAndNewlines)
        // A subject made from the words, left as it was while they changed, is made again: it never keeps
        // words the person removed.
        let madeAndKept = !draft.showsSubject && newSubject == draft.subject
        if !newWords.isEmpty { draft.words = TeamReportDraft.clamp(newWords, FixedChoices.teamReportWordsMaxScalars) }
        // A cleared subject is made again from the words.
        draft.subject = newSubject.isEmpty || madeAndKept ? TeamReportDraft.subject(from: draft.words)
            : TeamReportDraft.clamp(newSubject, FixedChoices.teamReportSubjectMaxScalars)
        if draft.facts == nil { draft.facts = facts }
        // Kept before anything is queued: after a crash the same report is queued again under this id,
        // never twice. The sealer refuses any id but a time-ordered one (UUIDv7, `Identifiers`).
        let client = Identifiers.makeClientID(nowMs: UInt64(max(0, Date().timeIntervalSince1970) * 1000)).uuidString.lowercased()
        entries[index].report = draft
        entries[index].reportState = .sending
        entries[index].reportClient = client
        entries[index].reportFailed = nil
        let now = Date()
        reportsToday.append(now)
        reserved[client] = now
        reportIntervals[client] = Signposts.signposter.beginInterval(Signposts.teamReportSend)
        if let settled { settledActions[client] = settled }
        save()
        Task {
            guard await queueReport(draft, client: client) else {
                // Nothing went: ready again, and the day's count gets its place back, once (a look at reports
                // meanwhile may have settled it).
                guard let i = entries.firstIndex(where: { $0.reportClient == client && $0.reportState == .sending }) else { return }
                entries[i].reportState = .ready
                entries[i].reportClient = nil
                entries[i].reportFailed = true
                release(client)
                if !isTrusted { append(TeamEntry(role: .assistant, text: line(.cantReach, lang))) }
                save()
                reportSettled(client, false)
                return
            }
            await followReports()
        }
        return true
    }

    @ObservationIgnored private var queuing: Set<String> = []
    /// Counts the reports queued; `queuedAt` holds the count when each was last queued, so a look at
    /// the outbox that began before that knows its "not there" is out of date.
    @ObservationIgnored private var queuedCount = 0
    @ObservationIgnored private var queuedAt: [String: Int] = [:]

    /// A report that did not go gives back its own place in the day's five. One with no place kept (an
    /// older log) keeps the count.
    private func release(_ client: String) {
        queuedAt[client] = nil
        guard let date = reserved.removeValue(forKey: client), let i = reportsToday.firstIndex(of: date) else { return }
        reportsToday.remove(at: i)
    }

    private func queueReport(_ draft: TeamReportDraft, client: String) async -> Bool {
        queuing.insert(client)
        defer { queuing.remove(client) }
        let shown = draft.facts ?? facts
        let report = TeamReport(
            id: draft.id, subject: draft.subject, words: draft.words, version: shown.version, build: shown.build, ios: shown.ios,
            device: shown.device, lang: shown.lang
        )
        let body = TeamBodies.report(report, subjectMax: FixedChoices.teamReportSubjectMaxScalars, wordsMax: FixedChoices.teamReportWordsMaxScalars)
        let queued: Bool
        do {
            _ = try await transport.send(body, clientID: client, stillWanted: { [weak self] in self.map { !$0.isClosed } ?? false })
            queued = true
        } catch {
            #if DEBUG
            DebugTouchLog.note("report queue failed: \(String(describing: error))")
            #endif
            queued = false
        }
        if queued {
            queuedCount += 1
            queuedAt[client] = queuedCount
        }
        return queued
    }

    @ObservationIgnored private var following = false
    /// A report went while the reports were already followed: the follow starts over.
    @ObservationIgnored private var followAgain = false

    /// Looks at reports on their way while the chat lives: quickly at first, then every 15 s, for at
    /// most ten minutes from the last one sent; the chat's next open looks again.
    private func followReports() async {
        guard !following else {
            followAgain = true
            return
        }
        following = true
        defer { following = false }
        let delays: [Double] = [0.5, 1, 2, 4, 8] + Array(repeating: 15, count: 38)
        repeat {
            followAgain = false
            for delay in delays {
                try? await Task.sleep(for: .seconds(delay))
                if isClosed { return }
                await settleReports()
                if !entries.contains(where: { $0.reportState == .sending }) { return }
                if followAgain { break }
            }
        } while followAgain && !isClosed
        // Ten minutes and still on its way: its interval ends here.
        for client in entries.filter({ $0.reportState == .sending }).compactMap(\.reportClient) {
            endReportInterval(client, "unsettled")
        }
    }

    /// "Sent" only once the server took a report; one it refused is ready again. True when none is
    /// still on its way.
    @discardableResult
    private func settleReports() async -> Bool {
        let sending = entries.filter { $0.reportState == .sending }.compactMap(\.reportClient)
        guard !sending.isEmpty, !isClosed else { return true }
        let looked = queuedCount
        let states = await transport.states(sending)
        var open = false
        // Chosen but never queued (the app ended in between): queued now, under the same id. Never one its
        // first send is still queuing.
        for client in sending where states[client] == nil && !queuing.contains(client) {
            // Queued after this look began: the next look sees it.
            if (queuedAt[client] ?? 0) > looked {
                open = true
                continue
            }
            guard let entry = entries.first(where: { $0.reportClient == client }), let draft = entry.report else { continue }
            if await queueReport(draft, client: client) {
                open = true
                continue
            }
            // Ready to send, never stuck on Sending.
            guard let i = entries.firstIndex(where: { $0.reportClient == client && $0.reportState == .sending }) else { continue }
            entries[i].reportState = .ready
            entries[i].reportClient = nil
            entries[i].reportFailed = true
            release(client)
            reportSettled(client, false)
        }
        for (client, state) in states {
            guard let i = entries.firstIndex(where: { $0.reportClient == client && $0.reportState == .sending }) else { continue }
            switch state {
            case .taken:
                reserved[client] = nil
                queuedAt[client] = nil
                entries[i].reportState = .sent
                let lang = entries[i].report?.facts?.lang ?? "en"
                append(TeamEntry(role: .assistant, text: line(.sent, lang)))
                reportSettled(client, true)
            case .refused:
                entries[i].reportState = .ready
                entries[i].reportClient = nil
                entries[i].reportFailed = true
                release(client)
                reportSettled(client, false)
            case .pending:
                open = true
            }
        }
        save()
        return !open && states.values.allSatisfy { $0 != .pending }
    }

    // MARK: Showing

    /// The real messages with the help log on this phone between them, in time order.
    public func merged(_ real: [ChatMessage], me: ChatPerson, plainTeam: ChatPerson?) -> [ChatMessage] {
        guard !entries.isEmpty else { return real }
        let team = plainTeam ?? ChatPerson(id: conversation, name: "Plain Team", handle: "plain.team")
        let blocked = transport.isBlocked()
        let local = entries.map { entry -> ChatMessage in
            let blockedOffer = isBlockedOffer(entry, blocked: blocked)
            var message = ChatMessage(
                id: entry.id, sender: entry.role == .me ? me : team, isOwn: entry.role == .me, text: shownText(entry, blocked: blocked), date: entry.date
            )
            // A place the cloud named shows only while Plain Team's key is the shipped one; the phone's own
            // places are the app's.
            let fromCloud = entry.layer == 2
            message.team = ChatTeamMark(
                // Only answers carry a caption, never a status line.
                byline: entry.role != .assistant || entry.status == true || blockedOffer ? nil : entry.ai == true ? .ai : .automatic,
                places: fromCloud && !isTrusted ? [] : HelpPlace.distinctCards(entry.places.compactMap(HelpPlace.init(id:))),
                // Not trusted: a report not sent yet is not offered, but stays in the log and shows again once
                // Plain Team can be reached safely.
                report: (isTrusted && !blocked) || entry.reportState == .sent ? entry.report : nil,
                reportState: entry.reportState, reportFailed: entry.reportFailed == true, reportLine: entry.report.map { ($0.facts ?? facts).line },
                device: entry.device, aiCard: entry.aiCard, isLocal: true
            )
            return message
        }
        // Both lists are in time order already (a tie keeps the real first).
        var out: [ChatMessage] = []
        out.reserveCapacity(real.count + local.count)
        var i = 0, j = 0
        while i < real.count || j < local.count {
            if j >= local.count || (i < real.count && real[i].date <= local[j].date) {
                out.append(real[i])
                i += 1
            } else {
                out.append(local[j])
                j += 1
            }
        }
        return out
    }

    private func isBlockedOffer(_ entry: TeamEntry, blocked: Bool) -> Bool { blocked && entry.report != nil && entry.reportState != .sent }

    private func shownText(_ entry: TeamEntry, blocked: Bool) -> String {
        isBlockedOffer(entry, blocked: blocked) ? line(.blocked, entry.report?.facts?.lang ?? HelpText.language(of: entry.text)) : entry.text
    }

    // MARK: Reporting an answer (docs/messages-moderation.md §5.1, team-report)

    /// Plain Team's answers as this chat shows them, for the report sheet: the AI's, the phone's own
    /// and its status lines. Never the person's questions, nor the AI card.
    public func shownAnswers() -> [ReportedAnswer] {
        let blocked = transport.isBlocked()
        return entries.compactMap { entry in
            guard entry.role == .assistant, entry.aiCard == nil, entry.consent == nil else { return nil }
            // "AI" only where the chat says so.
            let answer = ReportedAnswer(
                id: entry.id.uuidString.lowercased(), text: shownText(entry, blocked: blocked),
                ai: entry.ai == true && entry.status != true && !isBlockedOffer(entry, blocked: blocked), shownAt: entry.date, evidence: entry.evidence
            )
            return answer.text.isEmpty ? nil : answer
        }
    }

    /// Returns when the log on disk has been read, or the chat ended (at most 5 s): a report asked for
    /// at once still lists what the chat is about to show.
    public func whenLoaded() async {
        for _ in 0..<100 where !isLoaded && !isClosed {
            guard (try? await Task.sleep(for: .milliseconds(50))) != nil else { return }
        }
    }

    /// For a chat held open for days, asked each time Plain comes to the front.
    public func expireEvidence(now: Date = Date()) {
        guard entries.contains(where: { $0.evidence != nil && now.timeIntervalSince($0.date) >= TeamLogEvidence.keep }) else { return }
        dropOldEvidence(now: now)
        save()
    }

    private func dropOldEvidence(now: Date = Date()) {
        for i in entries.indices where entries[i].evidence != nil && now.timeIntervalSince(entries[i].date) >= TeamLogEvidence.keep {
            entries[i].evidence = nil
        }
    }

    // MARK: The list's row

    /// For the chat's row in the Messages list.
    public var latest: TeamLatestLine? { TeamLatestLine(entries) }

    // MARK: Log

    private func append(_ entry: TeamEntry) {
        guard !isClosed else { return }
        // The log stays in time order (`merged` relies on it).
        var entry = entry
        if let last = entries.last?.date, entry.date < last { entry.date = last }
        entries.append(entry)
        trimLog()
        save()
    }

    /// Keeps the newest `teamHelpLogLimit` entries. A report on its way, an open AI card and a question
    /// with no answer yet stay until they settle, whatever their age.
    private func trimLog() {
        var over = entries.count - FixedChoices.teamHelpLogLimit
        guard over > 0 else { return }
        var kept: [TeamEntry] = []
        kept.reserveCapacity(FixedChoices.teamHelpLogLimit)
        // The last folded line stays: it is the way back to the card.
        let folded = entries.last { $0.aiCard?.answer != nil }?.id
        for entry in entries {
            let settled = entry.reportState != .sending && (entry.consent == nil || entry.consent?.answer != nil) && entry.owed != true
                && (entry.aiCard == nil || entry.aiCard?.answer != nil) && entry.id != folded
            if over > 0, settled {
                over -= 1
                continue
            }
            kept.append(entry)
        }
        entries = kept
    }

    func save() {
        guard let logURL, isLoaded, !isClosed else { return }
        dropOldEvidence()
        let file = TeamLogFile(entries: entries, consent: consent, reports: reportsToday, reserved: reserved, notice: notice > 0 ? notice : nil,
                               noticeAt: noticeAt)
        // Saves run as tasks, which may reach the log's owner out of order: an older revision never lands
        // after a newer one.
        saveRevision += 1
        Task { [logStore, lease, saveRevision] in await logStore.write(file, to: logURL, lease: lease, revision: saveRevision) }
    }

    /// Cloud answers still awaited when the chat closed (tests).
    @ObservationIgnored private(set) var closedWaits = 0

    public func close() {
        isClosed = true
        consentGeneration += 1
        for wait in waiting.values {
            wait.deadline.cancel()
            Signposts.signposter.endInterval(wait.signpost, wait.interval, "closed")
            closedWaits += 1
        }
        waiting = [:]
        isWriting = false
        // No feedback: the screen is gone.
        settledActions = [:]
        for client in Array(reportIntervals.keys) { endReportInterval(client, "closed") }
        entries = []
        transport.onAnswer = nil
        loaded?.cancel()
        // Nothing this chat still has on its way is written. A delete erases the file through the engine's
        // erase owed (`MessagesService.eraseTeamHelpIfOwed`).
        if let logURL { Task { [logStore, lease] in await logStore.release(logURL, lease: lease) } }
    }
}

/// When the last cloud answers ran out of time, two within ten minutes, the phone answers at once
/// until one works again. One for the app's chats.
@MainActor
public final class TeamCloudHealth {
    private var failures: [Date] = []

    public init() {}

    public func isFailing(now: Date = Date()) -> Bool {
        let recent = failures.filter { now.timeIntervalSince($0) < FixedChoices.teamCloudFailingWindow }
        return recent.count >= FixedChoices.teamCloudFailuresToSkip
    }

    public func noteFailure(at date: Date = Date()) {
        failures = Array((failures + [date]).suffix(FixedChoices.teamCloudFailuresToSkip))
    }

    public func noteSuccess() { failures = [] }
}

/// The help log on disk: this phone only.
nonisolated struct TeamLogFile: Codable, Sendable {
    var entries: [TeamEntry]
    var consent: TeamConsent?
    var reports: [Date]
    /// Which place each report on its way holds (absent in older logs).
    var reserved: [String: Date]?
    /// The highest welcome notice shown on this device, and when (absent in older logs).
    var notice: Int?
    var noticeAt: Date?
}

/// What Plain Team's row in the Messages list says of the help log, whose entries are not messages
/// the engine knows.
nonisolated public struct TeamLatestLine: Hashable, Sendable {
    public var text: String
    public var date: Date
    public var isOwn: Bool

    /// Nil with no words: the AI card and its folded line are not messages.
    init?(_ entries: [TeamEntry]) {
        guard let last = entries.last(where: { !$0.text.isEmpty }) else { return nil }
        // Paragraphs on the row's one line.
        text = last.text.split(whereSeparator: \.isNewline).joined(separator: " ")
        date = last.date
        isOwn = last.role == .me
    }

    /// From the log's bytes, for a chat not opened in this run.
    public init?(log: Data) {
        guard let file = try? JSONDecoder().decode(TeamLogFile.self, from: log) else { return nil }
        self.init(file.entries)
    }
}

/// The help chat's words.
nonisolated public enum TeamWording {
    public static let automaticAnswers = String(localized: "Automatic answers")
    public static let answersWithAI = String(localized: "Answers with AI")
    /// Under each run of answers made on the phone.
    public static let automatic = String(localized: "Automatic")
    public static let ai = String(localized: "AI")
    public static let composerPlaceholder = String(localized: "Ask about Plain…")
    public static let sendToTeam = String(localized: "Send to the Team")
    public static let edit = String(localized: "Edit")
    public static let sending = String(localized: "Sending…")
    public static let sent = String(localized: "Sent")
    public static let open = String(localized: "Open")
    public static let reportTitle = String(localized: "Send to the Team")

    // Plain Team's server holds the same ask lines (tools/plain-friends/assist/device.go,
    // deviceAskLines); its test reads them here.
    public static let share = String(localized: "Share")
    public static let notNow = String(localized: "Not Now")
    public static let shared = String(localized: "Shared")
    public static let notShared = String(localized: "Not shared")

    /// In the question's language (English or Spanish).
    public static func deviceAsk(_ reason: TeamDeviceReason, lang: String) -> String {
        switch (reason, lang == "es") {
        case (.version, false): "Can I see these? Then I can check your version."
        case (.version, true): "¿Puedo ver estos datos? Así lo miro en tu versión."
        case (.screen, false): "Depends on your device. Can I see these?"
        case (.screen, true): "Depende de tu dispositivo. ¿Puedo ver estos datos?"
        case (.problem, false): "Can I see these? They'll help me look into it."
        case (.problem, true): "¿Puedo ver estos datos? Me ayudan a revisarlo."
        }
    }

    /// Under the device card's details: where they go.
    public static func deviceNote(lang: String) -> String {
        lang == "es" ? "Va a la IA de Plain para las respuestas de hoy." : "Goes to Plain's AI for today's answers."
    }

    /// The AI card's words, in the first question's language.
    public struct AICardWords: Sendable {
        public var title, body, link, notNow, allow, on, off: String
    }

    public static func aiCard(lang: String) -> AICardWords {
        lang == "es"
            ? AICardWords(
                title: "¿Responder con la IA de Plain?",
                body: "Tus mensajes aquí van a la IA de Plain para que responda.",
                link: "Política de privacidad", notNow: "Ahora no", allow: "Permitir",
                on: "Respuestas de la IA de Plain", off: "Respuestas automáticas"
            )
            : AICardWords(
                title: "Answer with Plain's AI?",
                body: "Your messages here go to Plain's AI so it can answer.",
                link: "Privacy Policy", notNow: "Not Now", allow: "Allow",
                on: "Answers from Plain's AI", off: "Automatic answers"
            )
    }

    /// The label under Plain Team's messages that would otherwise carry none, and so read as the
    /// team's, while its key is not the shipped one.
    public static let notVerified = String(localized: "Not verified")

}
