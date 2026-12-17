import BrowserCore
import Foundation
import MessagesCore
import Observation
import os
import PerfSignposts

// Plain Team's help chat (docs/research/team-friend-design.md §2, §4.3, §4.5, §9, §10.5; owner
// decisions of 2026-12-09). The person asks in their words and gets an answer at once from the
// help on the phone, or, after one yes, from the cloud (with the phone's answer as the fallback).
// What is asked and answered stays in a help log on this phone: it is not a message, never in the
// history log or a backup. Send to Abe sends a report; once the welcome that says Abe can read
// this chat was on screen here, each later question and the answer shown go to Plain Team for
// him (TeamChat+Log.swift).

/// One entry of the local help log.
nonisolated public struct TeamEntry: Codable, Hashable, Sendable, Identifiable {
    public enum Role: String, Codable, Sendable { case me, assistant }

    /// A report card's state.
    public enum ReportState: String, Codable, Sendable {
        /// Shown, not sent.
        case ready
        /// Tapped; the server has not taken it yet (offline, it waits like any message).
        case sending
        /// The server took it.
        case sent
    }

    public var id: UUID
    public var date: Date
    public var role: Role
    public var text: String
    /// Catalog ids: none, one, or two for the one-question form (§2.4).
    public var places: [String]
    /// A report card under the text: exactly what Send to Abe sends.
    public var report: TeamReportDraft?
    public var reportState: ReportState?
    /// The outbox id of the sent report, so its state settles after a relaunch too.
    public var reportClient: String?
    /// The last Send to Abe did not go (the server or the phone could not take it): the card says
    /// "Couldn't send" and offers Try Again, never a silent Ready (dry pass 2, 2026-12-16).
    public var reportFailed: Bool?
    /// The consent card (§10.5), with the question it holds until the person answers.
    public var consent: TeamConsentCard?
    /// 1: the help on the phone; 2: the cloud.
    public var layer: Int
    /// A question of the person's that has no answer yet (kept in the log: an app ended mid-wait
    /// answers it from the phone at the next open).
    public var owed: Bool?
    /// The AI wrote it: the server said so (`team_a`'s `ai`), never the text. Shows the "AI" byline.
    public var ai: Bool?
    /// A question asked after this device showed the welcome that says Abe can read the chat: it
    /// and the answer shown go to Plain Team for him (TeamChat+Log.swift).
    public var log: Bool?
    /// The device card (docs/research/team-assistant-next.md §2): the details that would go, and
    /// the person's choice once made.
    public var device: TeamDeviceCard?

    public init(id: UUID = UUID(), date: Date = Date(), role: Role, text: String, places: [String] = [], report: TeamReportDraft? = nil,
                consent: TeamConsentCard? = nil, layer: Int = 1, ai: Bool = false, device: TeamDeviceCard? = nil) {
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
    }
}

/// Plain Team's ask for the device details (docs/research/team-assistant-next.md §2): its fixed
/// words, the rows that would go, Share and Not Now. Nothing goes before Share; after a choice the
/// card folds to a capsule ("Shared", "Not shared") and the details never show as a message.
nonisolated public struct TeamDeviceCard: Codable, Hashable, Sendable {
    public enum Choice: String, Codable, Sendable { case shared, declined }

    /// The question the ask came for (its `team_q` id): Share or Not Now answers it.
    public var questionID: String
    /// That question's words: the phone answers it when no answer comes after the choice.
    public var question: String
    public var reason: TeamDeviceReason
    /// Exactly what Share sends, fixed when the card is made.
    public var details: TeamDeviceDetails
    public var choice: Choice?
    /// The person's entry that asked the question: the answer shown after the choice goes to
    /// Abe's reading log with it (nil in logs from before it was kept).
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

/// What a report card shows and sends (§9.2), all of it, fixed when the card is made: the subject
/// and the person's words (editable, within their limits), and the build, iOS, kind of device and
/// language they were made with.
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

    /// At most `max` Unicode scalars: what the card shows is what goes, never cut on the way.
    public static func clamp(_ s: String, _ max: Int) -> String {
        guard s.unicodeScalars.count > max else { return s }
        var out = String.UnicodeScalarView()
        out.append(contentsOf: s.unicodeScalars.prefix(max))
        return String(out)
    }

    /// The subject made on the phone from the person's first words (§9.2): the first sentence,
    /// at most eight words, capitalized; never written by a model.
    /// Whether the card shows the subject: only one the person wrote (Edit). The one made from
    /// the words is their first words cut, and the quote under it already shows them all (lead,
    /// 2026-12-16: the message once, as the quote, no cut summary over it). It still goes as the
    /// mail's subject, so nothing is sent that the card did not show.
    public var showsSubject: Bool { subject != Self.subject(from: words) }

    public static func subject(from words: String) -> String {
        let first = words.split(whereSeparator: { ".!?\n".contains($0) }).first.map(String.init) ?? words
        let picked = first.split(separator: " ").prefix(8).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard let head = picked.first else { return "Problem" }
        return clamp(head.uppercased() + picked.dropFirst(), FixedChoices.teamReportSubjectMaxScalars)
    }
}

/// The consent card (§10.5) and the question that waits for its answer.
nonisolated public struct TeamConsentCard: Codable, Hashable, Sendable {
    public enum Answer: String, Codable, Sendable { case yes, no }
    public var provider: String
    public var question: String
    public var answer: Answer?
    /// Questions asked while this card waited for its answer: they wait with it, and go the way
    /// it decides, in order (one card open per provider, never two that disagree).
    public var later: [String]?
    /// The person's entries of those questions, in the same order; nil for one asked before
    /// askers were kept (and the whole list absent in older logs).
    public var askers: [UUID?]?
    /// Every question the card holds, in the order asked.
    var questions: [String] { ([question] + (later ?? [])).filter { !$0.isEmpty } }

    /// Every question the card holds with the entry that asked it, when known.
    var held: [HeldQuestion] {
        let ids = askers ?? []
        return questions.enumerated().map { HeldQuestion(text: $0.element, asker: $0.offset < ids.count ? ids[$0.offset] : nil) }
    }
}

/// A question waiting on the consent card, and the person's entry that asked it.
struct HeldQuestion: Sendable {
    var text: String
    var asker: UUID?
}

/// The person's answer to the consent card, for one provider (§10.5). A new provider asks again.
/// `epoch` is the time of the answer in milliseconds: it only grows, on any device of the account,
/// so the bot keeps the newest word, and a fresh install never sends an older one.
nonisolated public struct TeamConsent: Codable, Hashable, Sendable {
    public var provider: String
    public var yes: Bool
    public var cardVersion: Int
    public var epoch: Int
}

/// What the chat needs from the network and the account, so the real service and the fixtures
/// drive the same chat.
@MainActor
public protocol TeamChatTransport: AnyObject {
    /// Plain Team's key is the shipped one (§6.2): only then does anything go to it.
    func isTrusted() async -> Bool
    /// The cloud provider while the server lets cloud answers run, else nil (§8.6).
    func assistOffer() async -> TeamAssistOffer?
    /// Queues a typed body for Plain Team under `clientID` (the same id twice is one item);
    /// returns its client id. `stillWanted` is asked right before it is queued: false sends nothing.
    func send(_ body: Data, clientID: String?, stillWanted: @escaping @MainActor () -> Bool) async throws -> String
    /// Where each sent body stands; an id the device does not know is missing.
    func states(_ ids: [String]) async -> [String: TeamSendState]
    /// Called with each AI answer that arrives.
    var onAnswer: (@MainActor (TeamAnswer) -> Void)? { get set }
    /// Whether Plain Team's key is the shipped one, from what this phone already stored: known
    /// before the chat's first frame (nil: not known yet).
    func trustNow() -> Bool?
    /// The cloud's offer as last read (outer nil: never read in this run).
    func cachedOffer() -> TeamAssistOffer??
    /// No network now: an AI question would only wait, so the phone answers.
    func isOffline() -> Bool
    /// This account blocked Plain Team: nothing goes to it, so the phone answers, as offline,
    /// and offers nothing that would send (lead, 2026-12-16).
    func isBlocked() -> Bool
}

extension TeamChatTransport {
    public func trustNow() -> Bool? { nil }
    public func cachedOffer() -> TeamAssistOffer?? { nil }
    public func isOffline() -> Bool { false }
    public func isBlocked() -> Bool { false }
}

/// Facts about this build and device that a report and a question carry (§9.2). A report carries
/// no model; a device card adds it (`TeamDeviceDetails`).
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

    /// The device class from a window's size and idiom: a narrow phone is small (the SE's 375
    /// points and less), a wide-regular screen is a tablet.
    public static func deviceClass(width: CGFloat, isPad: Bool) -> String {
        isPad ? "tablet" : (width < 390 ? "phone-small" : "phone-large")
    }

    /// "Plain 1.0 (2612091530) · iOS 27.2 · iPhone, large screen · English": the line the report
    /// card shows, exactly what goes.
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

/// A question to the cloud that waits for its answer.
private struct CloudWait {
    var question: String
    /// The person's entry that asked it.
    var asker: UUID?
    var fallback: TeamEntry
    var epoch: Int
    var deadline: Task<Void, Never>
    var interval: OSSignpostIntervalState
    /// The interval's name: `teamAnswer` for a question, `teamDevice` for the answer after a
    /// device card's choice.
    var signpost: StaticString = Signposts.teamAnswer
    /// The answer after a device card's choice: never another ask (never two in a row).
    var afterDevice = false
}

@MainActor
@Observable
public final class TeamChat {
    public let conversation: UUID
    /// The help log, oldest first.
    public internal(set) var entries: [TeamEntry] = []
    /// A cloud answer is being written: the real typing dots show (§2.4).
    public private(set) var isWriting = false
    /// Opened with nothing in it yet: the welcome may still be on its way, so its place shows as
    /// loading for `teamWelcomeWait` (a chat got back from New Message after a delete gets no
    /// welcome: then the wait ends and the chat is simply empty).
    public private(set) var awaitsWelcome = false
    /// Whether this chat may still get its welcome: false for one started again after a delete
    /// (set by its owner before the chat loads).
    public var expectsWelcome = true
    /// Blocked now (read live: a block made while the chat is open counts at once).
    public var isBlockedNow: Bool { transport.isBlocked() }
    /// Plain Team's key is the shipped one; false: "Plain Team can't be reached safely."
    public private(set) var isTrusted = false
    /// Whether `isTrusted` is known yet. Known at the first frame from what the phone stored
    /// (`TeamChatTransport.trustNow`); a question asked before it is known waits for it.
    public private(set) var trustKnown = false
    /// Cloud answers run for this person now (they said yes, the server allows it).
    public private(set) var answersWithAI = false
    /// The provider the server offers now, when cloud answers can run.
    public private(set) var provider: String?
    public private(set) var consent: TeamConsent?

    /// AI Answers shows in the chat's Info: once the person answered the card (§10.5), and only
    /// while the server offers cloud answers (it does wherever there is a Plain Team): without
    /// an offer On could show no card.
    public var showsAIAnswers: Bool { consent != nil && provider != nil }

    /// "Automatic answers", or "Answers with AI" once cloud answers run for this person (§2.1).
    public var label: String { answersWithAI ? TeamWording.answersWithAI : TeamWording.automaticAnswers }

    #if DEBUG
    /// The made-up data's frame strips (`-PlainTeamAnswerDelay <seconds>`): the phone's answer
    /// waits this long, so a capture sees it arrive after the tap's own motion has ended.
    @ObservationIgnored var debugAnswerDelay: Double = 0
    #endif

    @ObservationIgnored private let transport: any TeamChatTransport
    /// How the cloud did lately, shared by the app's chats (`MessagesServiceModel`).
    @ObservationIgnored private let cloudHealth: TeamCloudHealth
    @ObservationIgnored private var facts: TeamDeviceFacts
    /// The exact model a device card shows ("iPhone 17 Pro"), read once.
    @ObservationIgnored private let model: String
    @ObservationIgnored private let logURL: URL?
    /// The help log's one owner on this phone (`MessagesService.teamLog`), and this chat's lease
    /// on the file: a delete ends it, so a write of this chat never brings an erased log back.
    @ObservationIgnored private let logStore: TeamLogStore
    @ObservationIgnored private var lease = 0
    /// This chat's lease on the help log (`TeamLogStore`): an erase that ends it closes the chat.
    public var logLease: Int { lease }
    @ObservationIgnored private var saveRevision = 0
    @ObservationIgnored private var decider: HelpDecider?
    @ObservationIgnored private let helpData: @Sendable () -> Data?
    @ObservationIgnored private var waiting: [String: CloudWait] = [:]
    @ObservationIgnored private var reportsToday: [Date] = []
    /// Which of `reportsToday` each report on its way holds, by outbox id: a report that did not
    /// go gives back its own place, never another's.
    @ObservationIgnored private var reserved: [String: Date] = [:]
    @ObservationIgnored private var lastAssistCheck: Date?
    /// The chat's first read of the trust and the offer: a question asked before it ends waits
    /// for it (at most `teamCloudAnswerWait`), so it goes the normal way, never silently another.
    @ObservationIgnored private var firstRefresh: Task<Void, Never>?
    /// The offer is known (read in this run, by this chat or an earlier one).
    @ObservationIgnored private var offerKnown = false
    /// Questions waiting for the first read of the trust and the offer (the dots show meanwhile).
    @ObservationIgnored private var refreshWaits = 0
    /// The question of the one quiet try while the cloud is failing (`tryCloudQuietly`).
    @ObservationIgnored private var quietTry: String?
    /// The log on disk has been read: nothing is written before, so nothing is lost (asks that
    /// come first wait for it).
    @ObservationIgnored private var loaded: Task<Void, Never>?
    @ObservationIgnored private var isLoaded = false
    /// The chat was deleted or the account left: nothing is written or sent any more.
    @ObservationIgnored public private(set) var isClosed = false
    /// Moves on every consent change and at close: a question prepared under an older one is
    /// never queued (`stillWanted`).
    @ObservationIgnored private var consentGeneration = 0
    @ObservationIgnored private var lastTrustCheck: Date?
    /// How many reads of the trust and the kill switch have finished (tests wait for the first).
    @ObservationIgnored private(set) var refreshes = 0
    /// The highest welcome notice shown on this device, and when (TeamChat+Log.swift).
    @ObservationIgnored public internal(set) var notice = 0
    @ObservationIgnored var noticeAt: Date?

    /// - Parameters:
    ///   - helpData: the bundled help (`help.json`), read off the main thread.
    ///   - logURL: where the help log lives on this phone; nil keeps it in memory (fixtures).
    ///   - logStore: the help log's one owner on this phone (`MessagesService.teamLog`); a store of
    ///     its own by default (fixtures).
    ///   - logAfter: ends when the service's calls on the log queued so far have run
    ///     (`MessagesService.teamLogQueued`); the open waits for it.
    ///   - consent: the person's answer to the consent card when there is no log to read it from
    ///     (fixtures).
    ///   - model: the model a device card shows; this device's by default (`TeamDeviceModels`).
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
        // Known before the first frame, from what this phone stored: nothing pops in (lead,
        // 2026-12-16). The cloud's offer as last read in this run, too.
        if let trusted = transport.trustNow() {
            isTrusted = trusted
            trustKnown = true
        }
        if let offer = transport.cachedOffer() {
            provider = isTrusted ? offer?.provider : nil
            offerKnown = true
        }
        // The account's turn now, not when the open runs: a chat made before a sign-out never
        // opens the next account's log (job 20).
        let account = logStore.account
        loaded = Task { await self.start(account: account, after: logAfter) }
    }

    private func start(account: Int, after: Task<Void, Never>?) async {
        let data = helpData
        // Through the log's owner: nothing while an erase is owed, so a deleted log never returns.
        var stored: Data?
        if let logURL {
            // The service's calls on the log queued before this chat was made (a delete's, a
            // sign-out's) run first: an open never lands before them and loses its lease to them
            // (Codex r29).
            await after?.value
            if Task.isCancelled { return }
            (stored, lease) = await logStore.open(logURL, account: account)
            // Closed while the open waited (review r25): nothing more to load or save.
            if Task.isCancelled { return }
            // Refused: the account left, or the help chat was deleted, after this chat was made.
            // It held what was deleted, so it ends with nothing saved, also what was asked while
            // the open waited; the next chat starts on what is left.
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
            // What was asked while the log was read comes after it.
            entries = log.entries + entries
            consent = consent ?? log.consent
            reportsToday = log.reports
            reserved = log.reserved ?? [:]
            mergeNotice(log)
        }
        isLoaded = true
        // The welcome's dots only for a chat that has not had its welcome: never one started
        // again after a delete (its welcome came once) and never while blocked (nothing comes).
        if entries.isEmpty, expectsWelcome, !transport.isBlocked() {
            awaitsWelcome = true
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(FixedChoices.teamWelcomeWait))
                self?.awaitsWelcome = false
            }
        }
        // A notice shown while the log was read is kept with it.
        if !entries.isEmpty || notice > (log?.notice ?? 0) { save() }
        // The network checks run beside the chat; a question asked before the first one ends
        // waits for it (`waitForFirstRefresh`).
        firstRefresh = Task { await self.refresh(force: true) }
        // Questions the app ended before answering (mid-wait, or after the consent card's answer):
        // answered from the phone now. Not those on a card still waiting for its answer.
        if let log {
            let onOpenCards = Set(entries.flatMap { $0.consent?.answer == nil ? ($0.consent?.askers ?? []).compactMap { $0 } : [] })
            for owed in log.entries where owed.owed == true && owed.role == .me && !onOpenCards.contains(owed.id) {
                guard !isClosed else { return }
                let decision = await decide(owed.text)
                answerLocally(owed.text, decision: decision, lang: HelpText.language(of: owed.text), asker: owed.id)
            }
        }
    }

    /// Queues a body that needs no answer (a consent word), now, if the chat is still open.
    func sendNow(_ body: Data) async throws -> String {
        try await transport.send(body, clientID: nil, stillWanted: { [weak self] in self.map { !$0.isClosed } ?? false })
    }

    /// Reads Plain Team's trust again, at most every two seconds (a key change while the chat is
    /// open takes its cards and bylines away).
    public func recheckTrust() async -> Bool {
        // A read on its way: every caller waits for its answer, never the one from before it.
        if let trustRead { return await trustRead.value }
        if let lastTrustCheck, Date().timeIntervalSince(lastTrustCheck) < 2 { return isTrusted }
        return await readTrust()
    }

    /// Reads the key once for everyone asking meanwhile; dated when the answer is in.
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

    /// Reads the trust and the kill switch again (when the chat opens; the switch at most hourly,
    /// §8.6), and settles reports sent earlier.
    public func refresh(force: Bool = false) async {
        guard !isClosed else { return }
        // A fresh read (not the 2 s memory), shared with any read already on its way.
        lastTrustCheck = nil
        _ = await readTrust()
        if force || lastAssistCheck.map({ Date().timeIntervalSince($0) >= FixedChoices.teamAssistCheckInterval }) ?? true {
            lastAssistCheck = Date()
            // The app never names the provider or who processes the questions (owner, 2026-12-10:
            // "No name, link to privacy"): the provider's id only ties the person's answer to it,
            // so a new provider asks again. The policy the card links names the processor.
            let offer = await transport.assistOffer()
            provider = offer?.provider
            offerKnown = true
        }
        reconcileCards()
        answersWithAI = aiAnswersOn
        refreshes += 1
        if entries.contains(where: { $0.reportState == .sending }) { Task { await followReports() } }
    }

    /// Open consent cards follow the server's offer (§10.5). With an offer, each is tied to the
    /// provider as it is now. With none (a server with no Plain Team), no card can be answered: each
    /// leaves the chat, and the questions it held get the phone's answers.
    private func reconcileCards() {
        let open = entries.indices.filter { entries[$0].consent != nil && entries[$0].consent?.answer == nil }
        guard !open.isEmpty else { return }
        if let provider {
            var changed = false
            for i in open where entries[i].consent?.provider != provider {
                entries[i].consent?.provider = provider
                changed = true
            }
            if changed { save() }
            return
        }
        let held = open.flatMap { entries[$0].consent?.held ?? [] }
        let ids = Set(open.map { entries[$0].id })
        entries.removeAll { ids.contains($0.id) }
        save()
        guard !held.isEmpty else { return }
        Task {
            for question in held {
                guard !isClosed else { return }
                let interval = Signposts.signposter.beginInterval(Signposts.teamAnswer)
                let decision = await decide(question.text)
                answerLocally(question.text, decision: decision, lang: HelpText.language(of: question.text), asker: question.asker)
                Signposts.signposter.endInterval(Signposts.teamAnswer, interval, "1")
            }
        }
    }

    /// The device facts as the chat's window has them now (the device class follows the window).
    public func update(facts: TeamDeviceFacts) { self.facts = facts }

    // MARK: Asking

    /// The person asked something. The answer shows at once from the help on the phone, or after
    /// the cloud's answer (at most `teamCloudAnswerWait`).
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
            // No network: the phone answers at once, before any wait or card (lead, 2026-12-16).
            // Otherwise, asked before the trust and the offer are known: it waits for them (with
            // the typing dots), then goes the normal way, consent card and reading notice included.
            // Blocked counts as offline: the phone answers at once, no card, no cloud.
            let offline = transport.isOffline() || transport.isBlocked()
            if !offline { await waitForFirstRefresh() }
            markLoggable(asker)
            let decision = await decide(text)
            let lang = HelpText.language(of: text)
            // Danger, "tell Abe" and small talk are answered on the phone in every layer and never
            // go to a provider (§4.5).
            let local: Bool = switch decision {
            case .safety, .passOn, .smalltalk: true
            default: false
            }
            // Read again now: a block made while it waited counts (Codex, 2026-12-16).
            if !local, !offline, !transport.isBlocked(), isTrusted, let provider {
                if let consent, consent.provider == provider, consent.cardVersion == FixedChoices.teamConsentCardVersion {
                    if consent.yes {
                        await askCloud(text, decision: decision, lang: lang, provider: provider, epoch: consent.epoch, interval: interval, asker: asker)
                        return
                    }
                } else {
                    // The one moment the person decides (§10.5): the card holds the question. A
                    // card already waiting takes this one too, so there is never a second card.
                    if let open = entries.lastIndex(where: { $0.consent?.answer == nil && $0.consent?.provider == provider }) {
                        let held = entries[open].consent?.held ?? []
                        // Read before the write: an optional chain's write starts before its
                        // right side runs, so reading `entries` there is a conflicting access.
                        let later = (entries[open].consent?.later ?? []) + [text]
                        entries[open].consent?.later = later
                        // One asker per question, unknown for those of an older card.
                        entries[open].consent?.askers = held.map(\.asker) + [asker]
                        save()
                    } else {
                        var card = TeamConsentCard(provider: provider, question: text)
                        card.askers = [asker]
                        append(TeamEntry(role: .assistant, text: TeamWording.consentWords(lang: HelpText.language(of: text)).title, consent: card))
                    }
                    Signposts.signposter.endInterval(Signposts.teamAnswer, interval, "consent")
                    return
                }
            }
            #if DEBUG
            if debugAnswerDelay > 0 { try? await Task.sleep(for: .seconds(debugAnswerDelay)) }
            #endif
            answerLocally(text, decision: decision, lang: lang, asker: asker)
            Signposts.signposter.endInterval(Signposts.teamAnswer, interval, "1")
        }
    }

    /// Waits until the trust and the offer are known, at most `teamCloudAnswerWait`, with the
    /// typing dots meanwhile. Known already (the usual case): returns at once.
    private func waitForFirstRefresh() async {
        guard !(trustKnown && offerKnown), let firstRefresh else { return }
        refreshWaits += 1
        updateWriting()
        // Whichever comes first, the refresh or the wait's end; the other is let go.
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

    /// The typing dots: while a cloud answer is written, or while a question waits for the first
    /// read of the trust and the offer.
    private func updateWriting() {
        let writing = !waiting.isEmpty || refreshWaits > 0
        if isWriting != writing { isWriting = writing }
    }

    /// Runs its body once, whoever calls first.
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

    /// AI answers run for this person now: the same test `ask` makes before a question goes to the
    /// cloud (trusted, a provider, and a yes to this provider on this card). Read live, so Off in
    /// Info, No Thanks or a provider the person has not agreed to count at once.
    var aiAnswersOn: Bool {
        guard isTrusted, let provider, let consent else { return false }
        return consent.yes && consent.provider == provider && consent.cardVersion == FixedChoices.teamConsentCardVersion
    }

    private func line(_ key: HelpLine, _ lang: String) -> String {
        decider?.bundle.line(key, lang: lang) ?? key.fallback
    }

    private func article(_ index: Int) -> HelpArticle? {
        guard let decider, decider.bundle.articles.indices.contains(index) else { return nil }
        return decider.bundle.articles[index]
    }

    /// A report card for `text`, fixed now: what it shows is what goes.
    private func reportDraft(for text: String, lang: String) -> TeamReportDraft {
        var facts = facts
        facts.lang = lang
        return TeamReportDraft(subject: TeamReportDraft.subject(from: text), words: text, facts: facts)
    }

    /// The answer from the help on the phone (§2.4's states).
    func localEntry(for text: String, decision: HelpDecision, lang: String) -> TeamEntry {
        let entry = offeredEntry(for: text, decision: decision, lang: lang)
        // Not trusted: nothing that cannot work is offered, no Send to Abe card and no line that
        // offers one; the chat's changed-key notice says why (lead, 2026-12-16).
        // Blocked: the same, nothing that would send is offered.
        guard !isTrusted || transport.isBlocked(), entry.report != nil else { return entry }
        func places(_ a: HelpArticle?) -> [String] { a?.helpPlace.map { [$0.id] } ?? [] }
        // Blocked: what would offer Send to Abe says how to send it (owner's words, 2026-12-16).
        let cannotSend: HelpLine = transport.isBlocked() ? .blocked : .cantReach
        switch decision {
        case .problemArticle(let i):
            let a = article(i)
            return TeamEntry(role: .assistant, text: a?.answer(in: lang) ?? line(cannotSend, lang), places: places(a))
        case .problem:
            return TeamEntry(role: .assistant, text: line(.sorry, lang))
        default:
            return TeamEntry(role: .assistant, text: line(cannotSend, lang))
        }
    }

    /// The phone's answer as it is with Send to Abe on offer.
    private func offeredEntry(for text: String, decision: HelpDecision, lang: String) -> TeamEntry {
        func places(_ a: HelpArticle?) -> [String] { a?.helpPlace.map { [$0.id] } ?? [] }
        let report = reportDraft(for: text, lang: lang)
        switch decision {
        case .safety:
            return TeamEntry(role: .assistant, text: line(.safety, lang))
        case .passOn:
            return TeamEntry(role: .assistant, text: line(.passOn, lang), report: report)
        case .smalltalk(let key):
            // With AI answers off the phone says it is Plain Team's auto-helper, never the AI.
            return TeamEntry(role: .assistant, text: line(key.withAIAnswers(aiAnswersOn), lang))
        case .answer(let i):
            let a = article(i)
            return TeamEntry(role: .assistant, text: a?.answer(in: lang) ?? line(.notSure, lang), places: places(a))
        case .mightBe(let i):
            let a = article(i)
            return TeamEntry(role: .assistant, text: line(.mightBe, lang) + " " + (a?.answer(in: lang) ?? ""), places: places(a))
        case .clarify(let i, let j):
            let a = article(i), b = article(j)
            let question = (decider?.bundle.lines[lang]?["which"] ?? decider?.bundle.lines["en"]?["which"] ?? "{a}, or {b}?")
                .replacingOccurrences(of: "{a}", with: a?.title(in: lang) ?? "")
                .replacingOccurrences(of: "{b}", with: b?.title(in: lang) ?? "")
            return TeamEntry(role: .assistant, text: question, places: places(a) + places(b))
        case .problemArticle(let i):
            let a = article(i)
            return TeamEntry(
                role: .assistant, text: (a?.answer(in: lang) ?? "") + " " + line(.stillWrong, lang), places: places(a), report: report
            )
        case .problem:
            return TeamEntry(role: .assistant, text: line(.sorry, lang), report: report)
        case .notSure:
            return TeamEntry(role: .assistant, text: line(.notSure, lang), report: report)
        }
    }

    /// - Parameter asked: the cloud question's id when the question went to Plain Team first.
    private func answerLocally(_ text: String, decision: HelpDecision, lang: String, asker: UUID?, asked: String? = nil) {
        settle(asker)
        let answer = localEntry(for: text, decision: decision, lang: lang)
        append(answer)
        logShown(answer, for: asker, asked: asked)
    }

    /// The question of entry `asker` has its answer (it is appended next, and saved with it).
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
        // Withdrawn or closed meanwhile: nothing goes.
        guard !isClosed, consent?.yes == true, consent?.epoch == epoch, consent?.provider == provider,
              consent?.cardVersion == FixedChoices.teamConsentCardVersion else {
            settle(asker)
            append(fallback)
            logShown(fallback, for: asker, asked: nil)
            Signposts.signposter.endInterval(Signposts.teamAnswer, interval, "1")
            return
        }
        // No network: never queued for later (an answer after it comes back is of no use). The
        // cloud failed twice lately: it is down. Either way the phone's answer now, no dots.
        if transport.isOffline() || cloudHealth.isFailing() {
            settle(asker)
            append(fallback)
            logShown(fallback, for: asker, asked: nil)
            Signposts.signposter.endInterval(Signposts.teamAnswer, interval, "1")
            // Failing, online: the same question goes once more, quietly, to learn when the cloud
            // works again; its answer is never shown (two answers under one question confuse).
            if !transport.isOffline() { await tryCloudQuietly(text, lang: lang, provider: provider, epoch: epoch) }
            return
        }
        let id = UUID().uuidString.lowercased()
        let generation = consentGeneration
        // One deadline from here (or from the tap that let it go): preparing and queueing the
        // question count against the 6 s.
        isWriting = true
        let end = until ?? ContinuousClock.now.advanced(by: FixedChoices.teamCloudAnswerWait)
        let deadline = Task { [weak self] in
            try? await Task.sleep(until: end, clock: .continuous)
            guard !Task.isCancelled, let self else { return }
            // No answer in time (slow, down, over a cap, kill switch): the phone's answer, with
            // no error line (§2.4). A later answer to this id is dropped.
            if self.waiting[id] != nil { self.cloudHealth.noteFailure() }
            self.giveUp(id)
        }
        waiting[id] = CloudWait(question: text, asker: asker, fallback: fallback, epoch: epoch, deadline: deadline, interval: interval)
        let expires = Int(Date().timeIntervalSince1970 + FixedChoices.teamQuestionLifetime)
        // This build shows the device card: Plain Team may ask for the details (§2).
        let body = TeamBodies.question(
            id: id, text: text, build: facts.build, lang: lang, provider: provider, epoch: epoch, expires: expires,
            max: FixedChoices.teamQuestionMaxScalars, log: isLogged(asker), can: [TeamAnswer.deviceCardCapability]
        )
        let sent = try? await transport.send(body, clientID: nil, stillWanted: { [weak self] in
            guard let self else { return false }
            return !self.isClosed && self.consentGeneration == generation && self.waiting[id] != nil && self.consent?.yes == true
        })
        // Not queued (withdrawn, closed, untrusted, offline store): the phone's answer now.
        if sent == nil { giveUp(id) }
    }

    /// One quiet question while the cloud is failing, at most one at a time: an answer marks it
    /// working again and is dropped (`received`); none in time counts as one more failure.
    private func tryCloudQuietly(_ text: String, lang: String, provider: String, epoch: Int) async {
        guard quietTry == nil else { return }
        let id = UUID().uuidString.lowercased()
        quietTry = id
        let expires = Int(Date().timeIntervalSince1970 + FixedChoices.teamQuestionLifetime)
        let body = TeamBodies.question(
            id: id, text: text, build: facts.build, lang: lang, provider: provider, epoch: epoch, expires: expires,
            max: FixedChoices.teamQuestionMaxScalars, log: false, can: []
        )
        let sent = try? await transport.send(body, clientID: nil, stillWanted: { [weak self] in self.map { !$0.isClosed } ?? false })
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

    /// Ends a cloud wait with the phone's answer.
    private func giveUp(_ id: String) {
        guard let wait = waiting.removeValue(forKey: id) else { return }
        wait.deadline.cancel()
        updateWriting()
        // Dated when it shows, not when the question went: entries that came during the wait
        // stay before it.
        var fallback = wait.fallback
        fallback.date = Date()
        settle(wait.asker)
        // Logged before it is appended: an append at the log's cap may trim the question.
        logShown(fallback, for: wait.asker, asked: id)
        append(fallback)
        Signposts.signposter.endInterval(wait.signpost, wait.interval, "1")
    }

    private func received(_ answer: TeamAnswer) {
        // The quiet try's answer: the cloud works again; nothing shows.
        if answer.inReplyTo == quietTry {
            quietTry = nil
            cloudHealth.noteSuccess()
            return
        }
        // Only an answer to a question this device asked and still waits for (§18), under the
        // consent it was asked with.
        guard let wait = waiting[answer.inReplyTo] else { return }
        guard !isClosed, consent?.yes == true, consent?.epoch == wait.epoch else { return giveUp(answer.inReplyTo) }
        // A device ask comes only for a question, never right after a choice (never two in a row).
        if answer.kind == TeamAnswer.deviceKind, wait.afterDevice || answer.reason == nil { return giveUp(answer.inReplyTo) }
        waiting[answer.inReplyTo] = nil
        wait.deadline.cancel()
        cloudHealth.noteSuccess()
        updateWriting()
        if answer.kind == TeamAnswer.deviceKind, let reason = answer.reason {
            // The card's words are the app's own fixed line for the reason, never the server's
            // text; its rows are fixed now, and are exactly what Share sends.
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
        let shown = TeamEntry(role: .assistant, text: answer.text, places: place, report: report, layer: 2, ai: answer.ai)
        // Shown: now, and only now, it goes to Plain Team for Abe (docs/privacy.md, "the answer
        // shown"), read before the append, which may trim the question at the log's cap.
        logShown(shown, for: wait.asker, asked: answer.inReplyTo)
        append(shown)
        Signposts.signposter.endInterval(wait.signpost, wait.interval, "2")
    }

    // MARK: Device details (docs/research/team-assistant-next.md §2)

    /// What a device card shows and Share sends: this build, this iOS, this model, this kind of
    /// device, and the question's language.
    func deviceDetails(lang: String) -> TeamDeviceDetails {
        TeamDeviceDetails(version: facts.version, build: facts.build, ios: facts.ios, model: model, device: facts.device, lang: lang == "es" ? "es" : "en")
    }

    /// Share or Not Now on a device card. Share sends exactly the rows the card shows; Not Now
    /// sends only the choice. Either way the card folds, and the question it came for gets one
    /// more answer from the cloud, or the phone's after the wait.
    public func answerDevice(_ share: Bool, entry id: UUID) {
        guard !isClosed, let index = entries.firstIndex(where: { $0.id == id }), var card = entries[index].device, card.choice == nil else { return }
        let interval = Signposts.signposter.beginInterval(Signposts.teamDevice)
        // Cloud answers stopped since the ask (withdrawn, the key changed, switched off), or no
        // network now: nothing goes, so the card says Not shared and the phone answers.
        guard aiAnswersOn, let consent, !transport.isOffline() else {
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
        let epoch = consent.epoch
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
                return !self.isClosed && self.consentGeneration == generation && self.waiting[qid] != nil && self.consent?.yes == true
            })
            if sent == nil { giveUp(qid) }
        }
    }

    // MARK: Consent (§10.5)

    /// A consent epoch newer than any before it on this device, and (being the time) than any
    /// another device of the account sent earlier.
    private func nextEpoch() -> Int {
        max(Int(Date().timeIntervalSince1970 * 1000), (consent?.epoch ?? 0) + 1)
    }

    /// Continue or No Thanks on the consent card.
    public func answerConsent(_ yes: Bool, entry id: UUID) {
        guard !isClosed, let index = entries.firstIndex(where: { $0.id == id }), let card = entries[index].consent, card.answer == nil else { return }
        // Sure only on a card for the provider the server offers now.
        if yes, provider == nil || card.provider != provider { return }
        // This answer is the person's word for every card still open (an older one from before a
        // card held its later questions): none is left offering the other choice.
        var questions: [HeldQuestion] = []
        for i in entries.indices where entries[i].consent != nil && entries[i].consent?.answer == nil {
            questions += entries[i].consent?.held ?? []
            entries[i].consent?.answer = yes ? .yes : .no
        }
        let epoch = nextEpoch()
        consent = TeamConsent(provider: card.provider, yes: yes, cardVersion: FixedChoices.teamConsentCardVersion, epoch: epoch)
        consentGeneration += 1
        let token = consentGeneration
        // The questions the cards held, in order (a card shown from Info holds none).
        held[token] = questions
        save()
        let sent = Task {
            _ = try? await sendNow(TeamBodies.consent(
                provider: card.provider, cardVersion: FixedChoices.teamConsentCardVersion, state: yes ? .yes : .no, epoch: epoch
            ))
        }
        // No Thanks: from the phone at once; nothing waits for the network.
        guard yes else {
            Task {
                await answerHeldLocally(token)
                await refresh()
            }
            return
        }
        // Continue: to the cloud, all within one wait from the tap (the setting's send and the
        // fresh read of the key count against it); past it, the phone answers.
        let deadline = ContinuousClock.now.advanced(by: FixedChoices.teamCloudAnswerWait)
        if !questions.isEmpty { isWriting = true }
        Task { [weak self] in
            try? await Task.sleep(until: deadline, clock: .continuous)
            await self?.answerHeldLocally(token)
        }
        Task {
            await sent.value
            await refresh()
            // One question at a time leaves the held list, and each goes on its own: one whose
            // send stalls never holds back the next, and those not yet gone are the deadline's.
            while let question = takeHeld(token) {
                guard !isClosed else { return }
                let interval = Signposts.signposter.beginInterval(Signposts.teamAnswer)
                let decision = await decide(question.text)
                let lang = HelpText.language(of: question.text)
                if answersWithAI, let provider {
                    Task {
                        await askCloud(
                            question.text, decision: decision, lang: lang, provider: provider, epoch: epoch, interval: interval, until: deadline,
                            asker: question.asker
                        )
                    }
                } else {
                    answerLocally(question.text, decision: decision, lang: lang, asker: question.asker)
                    Signposts.signposter.endInterval(Signposts.teamAnswer, interval, "1")
                }
            }
            updateWriting()
        }
    }

    /// Questions a consent card held, by the answer's `consentGeneration`, until each is asked.
    @ObservationIgnored private var held: [Int: [HeldQuestion]] = [:]

    /// The next held question of answer `token`, taken off the list (nil when none is left).
    private func takeHeld(_ token: Int) -> HeldQuestion? {
        guard var questions = held[token], !questions.isEmpty else {
            held[token] = nil
            return nil
        }
        let first = questions.removeFirst()
        held[token] = questions.isEmpty ? nil : questions
        return first
    }

    /// The held questions of answer `token` not asked yet, from the phone.
    private func answerHeldLocally(_ token: Int) async {
        while let question = takeHeld(token) {
            guard !isClosed else { return }
            let interval = Signposts.signposter.beginInterval(Signposts.teamAnswer)
            let decision = await decide(question.text)
            answerLocally(question.text, decision: decision, lang: HelpText.language(of: question.text), asker: question.asker)
            Signposts.signposter.endInterval(Signposts.teamAnswer, interval, "1")
        }
        updateWriting()
    }

    /// AI Answers in the chat's Info (§10.5): On shows the card again first; Off stops at once
    /// (questions waiting get the phone's answer, a late answer is dropped) and tells Plain Team to
    /// delete this person's AI thread.
    /// - Returns: for On, the consent card the person answers next (the open one, or a new one):
    ///   the Info that asked closes and shows it in its own chat. Nil otherwise.
    @discardableResult
    public func setAIAnswers(_ on: Bool) -> UUID? {
        guard let current = consent, !isClosed else { return nil }
        if on {
            guard let provider, isTrusted else { return nil }
            // One open card at a time: the open one is shown, or a new one.
            if let open = entries.last(where: { $0.consent != nil && $0.consent?.answer == nil }) { return open.id }
            let card = TeamEntry(
                role: .assistant, text: TeamWording.consentTitle, consent: TeamConsentCard(provider: provider, question: "")
            )
            append(card)
            return card.id
        }
        let epoch = nextEpoch()
        consent = TeamConsent(provider: current.provider, yes: false, cardVersion: current.cardVersion, epoch: epoch)
        consentGeneration += 1
        answersWithAI = false
        for id in Array(waiting.keys) { giveUp(id) }
        save()
        Task { _ = try? await sendNow(TeamBodies.consent(provider: current.provider, cardVersion: current.cardVersion, state: .off, epoch: epoch)) }
        return nil
    }

    // MARK: Reports (§9)

    /// Any report the person sent reached Abe (`true`, as its card says Sent) or did not go
    /// (`false`, its card ready again), whichever screen sent it (the tests read it). A screen's
    /// own feedback is `sendReport`'s `settled`.
    @ObservationIgnored var onReportSettled: ((Bool) -> Void)?
    /// Each report's own feedback, by outbox id: the screen that sent it hears how it ended.
    @ObservationIgnored private var settledActions: [String: (Bool) -> Void] = [:]

    /// Each report's `team.report.send` interval, by outbox id: from its tap to how it ended.
    @ObservationIgnored private var reportIntervals: [String: OSSignpostIntervalState] = [:]

    /// Reports waiting for their feedback (tests).
    var reportsAwaitingFeedback: Int { settledActions.count }

    /// The report `client` ended: taken (Sent) or not (ready again).
    private func reportSettled(_ client: String, _ taken: Bool) {
        endReportInterval(client, taken ? "sent" : "failed")
        settledActions.removeValue(forKey: client)?(taken)
        onReportSettled?(taken)
    }

    private func endReportInterval(_ client: String, _ outcome: String) {
        guard let interval = reportIntervals.removeValue(forKey: client) else { return }
        Signposts.signposter.endInterval(Signposts.teamReportSend, interval, "\(outcome, privacy: .public)")
    }

    /// Send to Abe on a report card, with the card's subject and words as they are now (an edit
    /// passes the new ones). Everything else the card showed goes as it showed it.
    /// - Returns: whether the report went on its way (false: refused here, and the chat says why
    ///   when it is the key or the day's five). How it ends comes later, in `settled`.
    /// - Parameter settled: this report's own feedback when it ends (the screen that sent it).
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
        // Five a day per person (§9.6): the bot holds the same cap; this says it before sending.
        guard reportsToday.count < 5 else {
            append(TeamEntry(role: .assistant, text: line(.tooMany, lang)))
            return false
        }
        let newSubject = subject.trimmingCharacters(in: .whitespacesAndNewlines)
        let newWords = words.trimmingCharacters(in: .whitespacesAndNewlines)
        // A subject made from the words, left as it was while the words changed, is made again
        // from the new words: never shown as the person's own, never keeping words they removed.
        let madeAndKept = !draft.showsSubject && newSubject == draft.subject
        if !newWords.isEmpty { draft.words = TeamReportDraft.clamp(newWords, FixedChoices.teamReportWordsMaxScalars) }
        // A subject cleared in the editor is made again from the words, never the old one.
        draft.subject = newSubject.isEmpty || madeAndKept ? TeamReportDraft.subject(from: draft.words)
            : TeamReportDraft.clamp(newSubject, FixedChoices.teamReportSubjectMaxScalars)
        if draft.facts == nil { draft.facts = facts }
        // The outbox id is chosen and kept before anything is queued: after a crash the same
        // report is queued again under it, never twice.
        // An outbox id is a time-ordered client id (UUIDv7, `Identifiers`): the sealer refuses any
        // other, so a random UUID never left the phone (dry pass 2, 2026-12-16: every report failed).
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
                // Nothing went: the card is ready again, and the day's count gets its place back,
                // once (a look at reports meanwhile may have settled it already).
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
            // Its interval ends when it settles (`reportSettled`), whoever follows it.
            await followReports()
        }
        return true
    }

    /// Reports being queued now, by outbox id.
    @ObservationIgnored private var queuing: Set<String> = []
    /// Counts the reports queued; `queuedAt` holds the count when each was last queued, so a
    /// look at the outbox that began before that knows its "not there" is out of date.
    @ObservationIgnored private var queuedCount = 0
    @ObservationIgnored private var queuedAt: [String: Int] = [:]

    /// A report that did not go gives back its own place in the day's five. One from before
    /// places were kept by report keeps the count as it is (at most one fewer that day).
    private func release(_ client: String) {
        queuedAt[client] = nil
        guard let date = reserved.removeValue(forKey: client), let i = reportsToday.firstIndex(of: date) else { return }
        reportsToday.remove(at: i)
    }

    /// Queues a report exactly as its card showed it, under its own outbox id.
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
    /// A report went on its way while the reports were already followed: the follow starts over.
    @ObservationIgnored private var followAgain = false

    /// Looks at reports on their way while the chat lives: quickly at first, then every 15 s,
    /// for at most ten minutes from the last report sent; the chat's next open looks again. It
    /// ends only when no report on screen is on its way, a report sent meanwhile included.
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
        // Ten minutes and still on its way: the next open looks again; its interval ends here.
        for client in entries.filter({ $0.reportState == .sending }).compactMap(\.reportClient) {
            endReportInterval(client, "unsettled")
        }
    }

    /// Reports on their way: "Sent" only once the server took one (§7.5); one it refused is
    /// ready again. True when none is still on its way.
    @discardableResult
    private func settleReports() async -> Bool {
        let sending = entries.filter { $0.reportState == .sending }.compactMap(\.reportClient)
        guard !sending.isEmpty, !isClosed else { return true }
        let looked = queuedCount
        let states = await transport.states(sending)
        var open = false
        // Chosen but never queued (the app ended in between): queued now, under the same id.
        // Never one still being queued by its first send: one attempt per report at a time.
        for client in sending where states[client] == nil && !queuing.contains(client) {
            // Queued after this look began: its "not there" is out of date, the next look sees it.
            if (queuedAt[client] ?? 0) > looked {
                open = true
                continue
            }
            guard let entry = entries.first(where: { $0.reportClient == client }), let draft = entry.report else { continue }
            if await queueReport(draft, client: client) {
                open = true
                continue
            }
            // It could not be queued again: the card is ready to send, never stuck on Sending.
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
                // Its place in the day's five is kept, as it went.
                reserved[client] = nil
                queuedAt[client] = nil
                entries[i].reportState = .sent
                let lang = entries[i].report?.facts?.lang ?? "en"
                append(TeamEntry(role: .assistant, text: line(.sent, lang)))
                reportSettled(client, true)
            case .refused:
                // Not sent: ready again, and its place in the day's five is given back.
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

    /// The conversation as the screen shows it: the real messages (the welcome, Abe's replies,
    /// "fixed" lines) and the help log on this phone between them, in time order.
    public func merged(_ real: [ChatMessage], me: ChatPerson, plainTeam: ChatPerson?) -> [ChatMessage] {
        guard !entries.isEmpty else { return real }
        let team = plainTeam ?? ChatPerson(id: conversation, name: "Plain Team", handle: "plain.team")
        let blocked = transport.isBlocked()
        let local = entries.map { entry -> ChatMessage in
            // An offer of Send to Abe shown before a block says how to send it now, without its card.
            let blockedOffer = blocked && entry.report != nil && entry.reportState != .sent
            var message = ChatMessage(
                id: entry.id, sender: entry.role == .me ? me : team, isOwn: entry.role == .me,
                text: blockedOffer ? line(.blocked, entry.report?.facts?.lang ?? HelpText.language(of: entry.text)) : entry.text, date: entry.date
            )
            // A place the cloud named shows only while Plain Team's key is the shipped one; the
            // phone's own places are the app's (§6.2). The label shows whatever the trust.
            let fromCloud = entry.layer == 2
            message.team = ChatTeamMark(
                byline: entry.role != .assistant ? nil : entry.ai == true ? .ai : .automatic,
                places: fromCloud && !isTrusted ? [] : entry.places.compactMap(HelpPlace.init(id:)),
                // Not trusted: a report not sent yet is not offered; it stays in the log as it was
                // written, and shows again once Plain Team can be reached safely. One sent shows.
                report: (isTrusted && !blocked) || entry.reportState == .sent ? entry.report : nil,
                reportState: entry.reportState, reportFailed: entry.reportFailed == true, reportLine: entry.report.map { ($0.facts ?? facts).line }, consent: entry.consent,
                device: entry.device, isLocal: true
            )
            return message
        }
        // Both lists are in time order already; one merge keeps it (a tie keeps the real first).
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

    // MARK: Log

    private func append(_ entry: TeamEntry) {
        guard !isClosed else { return }
        // The log stays in time order (`merged` relies on it): never dated before the last entry.
        var entry = entry
        if let last = entries.last?.date, entry.date < last { entry.date = last }
        entries.append(entry)
        trimLog()
        save()
    }

    /// The log keeps its newest `teamHelpLogLimit` entries; the oldest go first, except a report
    /// on its way, a consent card not answered yet (its questions wait on it) and a question with
    /// no answer yet: they stay until they settle, so a report's Sent or its refusal (and its place
    /// in the day's five) still comes, and a question is answered even after a relaunch.
    private func trimLog() {
        var over = entries.count - FixedChoices.teamHelpLogLimit
        guard over > 0 else { return }
        var kept: [TeamEntry] = []
        kept.reserveCapacity(FixedChoices.teamHelpLogLimit)
        for entry in entries {
            let settled = entry.reportState != .sending && (entry.consent == nil || entry.consent?.answer != nil) && entry.owed != true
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
        let file = TeamLogFile(entries: entries, consent: consent, reports: reportsToday, reserved: reserved, notice: notice > 0 ? notice : nil,
                               noticeAt: noticeAt)
        // Saves run as tasks, which may reach the log's owner out of order: each carries its
        // revision, so an older snapshot never lands after a newer one (review r25).
        saveRevision += 1
        Task { [logStore, lease, saveRevision] in await logStore.write(file, to: logURL, lease: lease, revision: saveRevision) }
    }

    /// Ends the chat for good (it was deleted, or the account left): waits are cancelled, and
    /// nothing more is written or sent. A delete erases the log on disk through the engine's
    /// erase owed and the log's owner (design §7.4, §10.1; review r23).
    /// Cloud answers still awaited when the chat closed, each ended there (tests read it).
    @ObservationIgnored private(set) var closedWaits = 0

    public func close() {
        isClosed = true
        consentGeneration += 1
        // A cloud answer still awaited ends here, its interval with it: nothing will answer it.
        for wait in waiting.values {
            wait.deadline.cancel()
            Signposts.signposter.endInterval(wait.signpost, wait.interval, "closed")
            closedWaits += 1
        }
        waiting = [:]
        isWriting = false
        // Reports on their way end here for this chat: no feedback (its screen is gone), their
        // intervals closed.
        settledActions = [:]
        for client in Array(reportIntervals.keys) { endReportInterval(client, "closed") }
        entries = []
        transport.onAnswer = nil
        loaded?.cancel()
        // The lease ends: nothing this chat still has on its way is written. A delete erases the
        // file through the engine's erase owed (`MessagesService.eraseTeamHelpIfOwed`).
        if let logURL { Task { [logStore, lease] in await logStore.release(logURL, lease: lease) } }
    }
}

/// How cloud answers did lately (lead, 2026-12-16): when the last ones ran out of time, two
/// within ten minutes, the phone answers at once until one works again. One for the app's chats;
/// each chat its own where nothing shares one (fixtures, tests).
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

/// The help log on disk: this phone only (§10.1).
nonisolated struct TeamLogFile: Codable, Sendable {
    var entries: [TeamEntry]
    var consent: TeamConsent?
    var reports: [Date]
    /// Which place each report on its way holds (absent in logs from before it).
    var reserved: [String: Date]?
    /// The highest welcome notice shown on this device, and when (absent before it).
    var notice: Int?
    var noticeAt: Date?
}

/// The help chat's words (docs/ui-reference.md: every string earns its place).
nonisolated public enum TeamWording {
    public static let automaticAnswers = "Automatic answers"
    public static let answersWithAI = "Answers with AI"
    /// Under each run of automatic answers made on the phone.
    public static let automatic = "Automatic"
    /// Under each run of answers the AI wrote (owner, 2026-12-10).
    public static let ai = "AI"
    public static let composerPlaceholder = "Ask about Plain…"
    public static let sendToAbe = "Send to Abe"
    public static let edit = "Edit"
    public static let sending = "Sending…"
    public static let sent = "Sent"
    public static let open = "Open"
    public static let reportTitle = "Send to Abe"
    public static let reportFooter = "He gets this by email and may reply here."
    public static let consentTitle = "Answers with AI"
    /// The consent card's yes, in Plain Team's voice (owner, 2026-12-10: casual, short).
    public static let consentYes = "Sure"
    public static let noThanks = "No Thanks"
    public static let aiAnswers = "AI Answers"

    // Device details on request (docs/research/team-assistant-next.md §2). The ask lines are in
    // Plain Team's casual voice (owner, 2026-12-10); the card under them shows every detail that
    // would go. Plain Team's server holds the same ask lines (tools/plain-friends/assist/device.go,
    // deviceAskLines); its test reads them here.
    public static let share = "Share"
    public static let notNow = "Not Now"
    public static let shared = "Shared"
    public static let notShared = "Not shared"

    /// The ask's fixed line for its reason, in the question's language (English or Spanish).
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

    /// The consent card's words (§10.5), approved by the owner verbatim (2026-12-10: "short like a
    /// cool company employee DMing you"). Plain's own AI: no provider's name, not the words "AI
    /// provider". Under them, the small `consentLink`; the policy names who processes questions and
    /// what is kept. The device details are not here: the device card asks at that moment and
    /// shows its four rows.
    public static let consentBody = "Plain's AI here. OK if I read your question and the last day of this chat?"
    /// The small link under `consentBody`: the words that open the privacy policy.
    public static let consentLink = "Privacy Policy"

    /// The consent card's five strings, in the question's language as Plain Team's own lines are
    /// (lead, 2026-12-16). Spanish is the English words until the owner has said yes to the Spanish
    /// ones (the card's version stays: a yes on the English card counts for both while the meaning
    /// is the same).
    public struct ConsentWords: Equatable, Sendable {
        public let title, body, link, no, yes: String
    }

    public static func consentWords(lang: String) -> ConsentWords {
        switch lang {
        // "es": the owner's Spanish words go here once approved.
        default: ConsentWords(title: consentTitle, body: consentBody, link: consentLink, no: noThanks, yes: consentYes)
        }
    }

    /// Plain Team's AI answers' own label while Plain Team's key is not the shipped one: under each
    /// of its messages that would otherwise carry none (and so read as Abe's) (lead, 2026-12-16).
    public static let notVerified = "Not verified"

}
