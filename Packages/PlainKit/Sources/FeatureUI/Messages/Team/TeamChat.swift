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
    /// A consent card in an older build's log (§10.5; none since 2026-12-17): read only to drop it.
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
    /// A status line, not an answer (the unavailable and blocked lines): no caption under it
    /// (owner, 2026-12-17: no automatic answers, so nothing reads "Automatic").
    public var status: Bool?
    /// The card that asks whether Plain's AI may answer (team-ai-consent, 2026-12-20), with the
    /// questions that wait on it.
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
    /// A subject that is the words themselves, case and punctuation aside, is not shown either
    /// (design lead, 2026-12-18: the same words twice): the quote keeps them as the person wrote
    /// them, and the subject still goes as the mail's subject.
    public var showsSubject: Bool {
        subject != Self.subject(from: words) && Self.plain(subject) != Self.plain(words)
    }

    /// Lowercased, punctuation dropped ("don't" is "dont"), words one space apart: how two texts
    /// are compared.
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

/// The one moment the person decides whether Plain's AI answers (team-ai-consent, 2026-12-20;
/// App Review 5.1.2(i)): shown under their first question, which waits on it with any asked
/// meanwhile. Allow sends them to Plain's AI; Not Now gives them Plain Team's automatic answers.
/// After a choice it folds to one quiet line ("Answers from Plain's AI", "Automatic answers"),
/// which opens the card again (owner, 2026-12-27).
nonisolated public struct TeamAICard: Codable, Hashable, Sendable {
    public enum Answer: String, Codable, Sendable { case yes, no }
    /// The card's own id: its view folds and opens with motion only for this card.
    public var id: UUID
    /// The card's language: the first question's (`en` or `es`).
    public var lang: String
    public var answer: Answer?
    /// The person's entries whose questions wait on it, in the order asked.
    public var held: [UUID]

    public init(id: UUID = UUID(), lang: String, answer: Answer? = nil, held: [UUID]) {
        self.id = id
        self.lang = lang
        self.answer = answer
        self.held = held
    }
}

/// An older build's consent card (§10.5), as its log holds it: decoded only so the chat can drop it.
nonisolated public struct TeamConsentCard: Codable, Hashable, Sendable {
    public enum Answer: String, Codable, Sendable { case yes, no }
    public var provider: String
    public var question: String
    public var answer: Answer?
    public var later: [String]?
    public var askers: [UUID?]?
}

/// The person's answer to the consent card (§10.5). Since team-ai-consent the provider is always
/// `auto` (the phone never knows it) and the card's version is `teamConsentCardVersion`; one
/// from an older card counts as no answer, so the card shows once more.
/// `epoch` is the time of the answer in milliseconds: it only grows, on any device of the account,
/// so the bot keeps the newest word, and a fresh install never sends an older one.
nonisolated public struct TeamConsent: Codable, Hashable, Sendable {
    public var provider: String
    public var yes: Bool
    public var cardVersion: Int
    public var epoch: Int
    /// With a yes, the epoch below which every no is older than it: the newest no this phone knew of
    /// when the person chose, or the yes Plain Team told; nil with none.
    public var after: Int?
    /// This phone's own choice, not yet queued for Plain Team: its word does not change it, and it
    /// goes again. Nil once queued.
    public var unsent: Bool?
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

    /// The line under Plain Team's name: "Answers with AI" once the person allowed Plain's AI and
    /// Plain Team can be reached safely; "Automatic answers" after Not Now, or while it cannot be
    /// reached safely; nothing before a choice, so it never contradicts the welcome (design lead,
    /// team-ai-consent).
    public var label: String? {
        guard isTrusted else { return TeamWording.automaticAnswers }
        switch aiChoice {
        case true?: return TeamWording.answersWithAI
        case false?: return TeamWording.automaticAnswers
        case nil: return nil
        }
    }

    /// The person's choice about Plain's AI on this account, as this phone knows it: true (Allow),
    /// false (Not Now, or Off in Info), nil (not answered on the current card).
    public var aiChoice: Bool? {
        guard let consent, consent.provider == Self.autoProvider, consent.cardVersion == FixedChoices.teamConsentCardVersion else { return nil }
        return consent.yes
    }

    #if DEBUG
    /// The made-up data's frame strips (`-PlainTeamAnswerDelay <seconds>`): the phone's answer
    /// waits this long, so a capture sees it arrive after the tap's own motion has ended.
    @ObservationIgnored var debugAnswerDelay: Double = 0
    #endif

    /// Questions sent again once after Plain Team turned them back for want of a yes this phone
    /// had (its yes had not arrived yet).
    @ObservationIgnored private var askedAgain: Set<UUID> = []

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
    /// When this run asked Plain Team for the account's AI choice (a `team_consent` "ask"); nil
    /// before it asked. A question waits for the answer, at most `teamConsentAskWait` from here.
    @ObservationIgnored private var choiceAskedAt: ContinuousClock.Instant?
    /// Plain Team said the account has not answered yet ("none"): a question shows the card at once.
    @ObservationIgnored private var accountUnanswered = false
    /// The choice sent again because Plain Team said another, by its epoch: once each.
    @ObservationIgnored private var resentChoice: Int?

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
            // A consent card from an older build (owner, 2026-12-17: none any more) leaves the
            // chat; the questions it held are owed, and are answered below.
            entries = log.entries.filter { $0.consent == nil } + entries
            dropOldEvidence()
            // A word from Plain Team that came while the log was read meets the stored choice: the
            // newer one stands, and the lines say it.
            let heard = consent
            consent = Self.merged(heard, log.consent)
            if let choice = aiChoice { foldLines(to: choice) }
            // The stored one stands and was never queued: it goes now.
            if let heard, let consent, consent.yes != heard.yes, consent.unsent == true { sendChoiceAgain(consent) }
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
        // Questions the app ended before answering (mid-wait, or held by an older build's consent
        // card): answered from the phone now. Not those waiting on an open AI card: they keep
        // waiting for the person's choice.
        let onOpenCard = Set(entries.flatMap { $0.aiCard?.answer == nil ? $0.aiCard?.held ?? [] : [] })
        if !onOpenCard.isEmpty {
            // An open card whose choice is known now (Plain Team's word came while the log was
            // read): it settles, and its questions go the chosen way (Codex r1).
            await waitForFirstRefresh()
            if let choice = aiChoice, !isClosed { choose(choice, epoch: consent?.epoch ?? 0, send: false) }
        }
        if let log, log.entries.contains(where: { $0.owed == true && $0.role == .me && !onOpenCard.contains($0.id) }) {
            // The trust first, so a trusted chat never settles them as "can't reach" (Codex r2).
            await waitForFirstRefresh()
            for owed in log.entries where owed.owed == true && owed.role == .me && !onOpenCard.contains(owed.id) {
                guard !isClosed, entries.contains(where: { $0.id == owed.id && $0.owed == true }) else { continue }
                let decision = await decide(owed.text)
                let lang = HelpText.language(of: owed.text)
                // Ended before the choice was known or used (Codex r1): the way the account's
                // choice says. After Allow the question may have gone already, and offline nothing
                // can go: the phone's line.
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

    /// Queues a body that needs no answer (a log), now, if the chat is still open.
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
            // "No name, link to privacy"); every question goes as `autoProvider` whatever this says.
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
            // No network: no wait (lead, 2026-12-16). Blocked counts as offline. Danger and "tell
            // the team" are answered on the phone in every layer and never go to a provider (§4.5),
            // with no wait either. Everything else goes the way the person chose on the AI card:
            // Plain's AI, or Plain Team's automatic answers; with no choice yet, the card asks and
            // the question waits on it (team-ai-consent). Asked before the trust is known it waits
            // for it (with the typing dots), then goes the normal way, reading notice included.
            let offline = transport.isOffline() || transport.isBlocked()
            let decision = await decide(text)
            let lang = HelpText.language(of: text)
            let local: Bool = switch decision {
            case .safety, .passOn: true
            default: false
            }
            if !local, !offline { await waitForFirstRefresh() }
            markLoggable(asker)
            // Danger, "tell the team", and a chat that can't send (untrusted, blocked): the
            // phone's own lines, as always.
            guard !local, isTrusted, !transport.isBlocked() else {
                answerLocally(text, decision: decision, lang: lang, asker: asker)
                Signposts.signposter.endInterval(Signposts.teamAnswer, interval, "1")
                return
            }
            // The account's choice about Plain's AI (team-ai-consent): on a device that does not
            // know it yet, the question waits briefly for Plain Team's word (the dots show).
            if aiChoice == nil, !offline { await waitForAccountChoice() }
            switch aiChoice {
            case true?:
                // An account that allowed it with no line here: the same, for Not Now.
                if !entries.contains(where: { $0.aiCard != nil }) { appendChoiceLine(true, lang: lang) }
                // Offline: the unavailable line at once, as before (`askCloud`).
                await askCloud(
                    text, decision: decision, lang: lang, provider: Self.autoProvider, epoch: consent?.epoch ?? 0, interval: interval, asker: asker
                )
            case false?:
                #if DEBUG
                if debugAnswerDelay > 0 { try? await Task.sleep(for: .seconds(debugAnswerDelay)) }
                #endif
                // A declined account with no line here (another device said Not Now, or a
                // reinstall): the folded line comes first, so Allow stays one tap away (Codex r1).
                if !entries.contains(where: { $0.aiCard != nil }) { appendChoiceLine(false, lang: lang) }
                answerAutomatically(text, decision: decision, lang: lang, asker: asker)
                Signposts.signposter.endInterval(Signposts.teamAnswer, interval, "1")
            case nil:
                hold(asker, lang: lang)
                Signposts.signposter.endInterval(Signposts.teamAnswer, interval, "consent")
            }
        }
    }

    /// Waits until the trust and the offer are known, at most `teamCloudAnswerWait`, with the
    /// typing dots meanwhile. Known already (the usual case): returns at once.
    private func waitForFirstRefresh() async {
        // Only the trust matters now: every question goes to the AI whatever the offer says.
        guard !trustKnown, let firstRefresh else { return }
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

    /// A question to Plain's AI and a choice about it name this provider: the phone never knows
    /// which company answers (owner, 2026-12-10, "No name, link to privacy"); the bot answers with
    /// its own, and only under the account's yes (team-ai-consent).
    static let autoProvider = "auto"

    /// What a question says this build can show besides answers: the device card, and the AI card
    /// (without a yes, the bot answers with the account's choice instead of the AI's answer).
    /// It takes a no after a yes, too.
    static let capabilities = [TeamAnswer.deviceCardCapability, TeamAnswer.consentCardCapability, TeamAnswer.consentOffCapability]

    /// Questions go to Plain's AI now: the person allowed it, its key is the shipped one and it is
    /// not blocked. Read live.
    var aiAnswersOn: Bool { isTrusted && !transport.isBlocked() && aiChoice == true }

    // MARK: Plain's AI: the card and the choice (team-ai-consent, 2026-12-20)

    /// Asks Plain Team once per run for the account's choice, when this phone does not know it (a
    /// new device, a reinstall, the first open since the card came back). Only while it can send.
    private func askAccountChoiceIfNeeded() {
        // Once per run, whatever this phone knows: Plain Team's record is the account's, and a
        // choice this phone could not send, or a change it missed, is set right by the answer
        // (Codex r1). A failed ask is asked again at the next refresh or question.
        guard choiceAskedAt == nil, isTrusted, !transport.isBlocked(), !transport.isOffline(), !isClosed else { return }
        choiceAskedAt = .now
        let body = TeamBodies.consent(provider: Self.autoProvider, cardVersion: FixedChoices.teamConsentCardVersion, state: .ask, epoch: 0)
        Task {
            if (try? await sendNow(body)) == nil { choiceAskedAt = nil }
        }
    }

    /// A question on a device that does not know the account's choice waits for Plain Team's word,
    /// at most `teamConsentAskWait` from the ask, with the typing dots. Returns at once when the
    /// choice is known, Plain Team said there is none, or no ask is on its way.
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

    /// The question of entry `asker` waits on the AI card: the open one, or a new one under it.
    /// Never two open cards.
    private func hold(_ asker: UUID, lang: String) {
        guard !isClosed else { return }
        if let open = entries.lastIndex(where: { $0.aiCard != nil && $0.aiCard?.answer == nil }) {
            entries[open].aiCard?.held.append(asker)
            save()
            return
        }
        var card = TeamEntry(role: .assistant, text: "", aiCard: TeamAICard(lang: lang == "es" ? "es" : "en", held: [asker]))
        // The card is not an answer: no caption under it.
        card.status = true
        append(card)
    }

    /// Allow or Not Now on the AI card: the choice is kept on this phone and goes to Plain Team for
    /// the account (every device of it hears), and the questions that waited go the chosen way, in
    /// order.
    public func answerAICard(_ yes: Bool, entry id: UUID) {
        guard !isClosed, let index = entries.firstIndex(where: { $0.id == id }), entries[index].aiCard?.answer == nil else { return }
        choose(yes, epoch: nextEpoch(), send: true)
    }

    /// A tap on the folded line: the same card opens again in place, so the person can allow
    /// Plain's AI after Not Now (owner, 2026-12-20) or turn it off after Allow (owner, 2026-12-27).
    /// Until they pick, the choice they made stands.
    public func reopenAICard(entry id: UUID) {
        guard !isClosed, let index = entries.firstIndex(where: { $0.id == id }), entries[index].aiCard?.answer != nil else { return }
        entries[index].aiCard?.answer = nil
        // Nothing waits on it now: its questions went the way chosen then.
        entries[index].aiCard?.held = []
        save()
    }

    /// A consent epoch newer than any before it on this device and (being the time) than any other
    /// device of the account sent earlier: the newest choice wins everywhere.
    private func nextEpoch() -> Int {
        max(Int(Date().timeIntervalSince1970 * 1000), (consent?.epoch ?? 0) + 1)
    }

    /// Records a choice, settles every open card with it, and answers what waited on them.
    /// - Parameters:
    ///   - send: the choice is this device's own (false: Plain Team told it).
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
        // The lines of earlier choices say it too, with nothing answered again.
        foldLines(to: yes)
        save()
        // A no: answers still awaited from the AI end now with the phone's own.
        if !yes { for id in Array(waiting.keys) { giveUp(id, automatic: true) } }
        guard send || !held.isEmpty else { return }
        // The choice is queued before the questions it lets through, in one task, so Plain Team
        // reads it first (Codex r1).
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

    /// Every folded line says the choice as it is now.
    private func foldLines(to yes: Bool) {
        let answer: TeamAICard.Answer = yes ? .yes : .no
        for i in entries.indices where entries[i].aiCard?.answer != nil && entries[i].aiCard?.answer != answer { entries[i].aiCard?.answer = answer }
    }

    /// This phone's choice, to Plain Team for the account. A failed send goes again
    /// at Plain Team's next word (each run asks for one).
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

    /// Someone allowed with no card here (before the card existed, on another phone, before a
    /// reinstall) has no line to turn it off with: it shows as the chat opens, so they need not ask first.
    private func showAllowedLineIfNeeded() {
        guard isLoaded, !isClosed, aiAnswersOn, !entries.isEmpty, !entries.contains(where: { $0.aiCard != nil }) else { return }
        appendChoiceLine(true, lang: entries.last { $0.role == .me }.map { HelpText.language(of: $0.text) } ?? facts.lang)
    }

    /// Two copies of the account's choice, the one Plain Team sent in this run and the stored one:
    /// the newer, and a no when they are as old. A stored yes that did not know of the no Plain Team
    /// tells does not stand against it. One from an older card is no choice.
    static func merged(_ live: TeamConsent?, _ stored: TeamConsent?) -> TeamConsent? {
        guard let live, let stored else { return live ?? stored }
        guard stored.provider == autoProvider, stored.cardVersion == FixedChoices.teamConsentCardVersion else { return live }
        if stored.unsent == true, !stored.yes { return stored }
        if stored.yes, !live.yes { return (stored.after ?? 0) >= live.epoch ? stored : live }
        return stored.epoch > live.epoch || (stored.epoch == live.epoch && !stored.yes) ? stored : live
    }

    /// Plain Team's word about the account's choice (`team_a` of kind `consent`): the answer to this
    /// device's ask, the news of a change on another device, or the answer to a question asked
    /// under a yes the account no longer has.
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
            // A no from any device counts here too (owner, 2026-12-27), unless this phone's Allow
            // came after it: then that Allow has not reached Plain Team, and goes again.
            if aiChoice == true, let consent, epoch > 0, (consent.after ?? 0) >= epoch {
                sendChoiceAgain(consent)
            } else if aiChoice != false {
                choose(false, epoch: epoch, send: false)
            } else {
                heardAgain(epoch)
            }
        default:
            // "none": Plain Team has no answer on the current card. This phone's own choice never
            // reached it: it goes again. With none here either, a question shows the card at once.
            if aiChoice != nil, let consent {
                Task { await sendChoice(consent) }
            } else {
                accountUnanswered = true
            }
        }
        showAllowedLineIfNeeded()
        // A question Plain Team turned back for want of a yes: it goes the way the account's
        // choice now says (the card, the automatic answer, or once more to Plain's AI after the
        // yes went again), never unanswered.
        guard let wait = waiting.removeValue(forKey: answer.inReplyTo) else { return }
        wait.deadline.cancel()
        updateWriting()
        Signposts.signposter.endInterval(wait.signpost, wait.interval, "consent")
        guard let asker = wait.asker else { return }
        switch aiChoice {
        case true?:
            // This phone's yes had not reached Plain Team (it goes again above, first): the
            // question goes once more; a second turn-back gets the phone's line.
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

    /// Plain Team repeated the choice this phone knows: its record may be the newer one, and the
    /// next choice has to come after it. A card opened again stays open.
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
            // Not after a newer choice.
            guard consent?.epoch == choice.epoch, consent?.yes == choice.yes else { return }
            await sendChoice(choice)
        }
    }

    /// Plain Team's automatic answer from the help on the phone (Not Now on the AI card; owner,
    /// 2026-12-20, #35: "if not answers will be automated and not as specific"): an article and its
    /// place, the "might be" and "which one?" forms, or "not sure" and a problem's lines with Send
    /// to the Team under them. Never a dead end. Danger and "tell the team" as always.
    private func automaticEntry(for text: String, decision: HelpDecision, lang: String) -> TeamEntry {
        func places(_ a: HelpArticle?) -> [String] { a?.helpPlace.map { [$0.id] } ?? [] }
        let report = reportDraft(for: text, lang: lang)
        switch decision {
        case .safety, .passOn:
            return localEntry(for: text, decision: decision, lang: lang)
        case .smalltalk(let key):
            // The phone says it is Plain Team's auto-helper, never the AI.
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

    /// The unavailable line in any language the help has, or its built-in words.
    private func isUnavailableLine(_ text: String) -> Bool {
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if words == HelpLine.unavailable.fallback { return true }
        return decider?.bundle.lines.values.contains { $0[HelpLine.unavailable.rawValue] == words } ?? false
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

    /// The phone's own answer: the danger line, "tell the team"'s card, or, when Plain Team's AI
    /// cannot answer (no network, the AI down or late, no offer), the unavailable line with Send to
    /// the Team. The phone gives no help answers of its own (owner, 2026-12-17: "just have it be AI").
    func localEntry(for text: String, decision: HelpDecision, lang: String) -> TeamEntry {
        if case .safety = decision { return TeamEntry(role: .assistant, text: line(.safety, lang)) }
        // Not trusted: nothing that cannot work is offered, no card and no line that offers one;
        // the chat's changed-key notice says why (lead, 2026-12-16). Blocked: the line says how
        // to send it (owner's words, 2026-12-16).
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
        guard !isClosed, aiAnswersOn else {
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
            max: FixedChoices.teamQuestionMaxScalars, log: isLogged(asker), can: Self.capabilities
        )
        let sent = try? await transport.send(body, clientID: nil, stillWanted: { [weak self] in
            guard let self else { return false }
            return !self.isClosed && self.consentGeneration == generation && self.waiting[id] != nil && !self.transport.isBlocked()
        })
        // Not queued (withdrawn, closed, untrusted, offline store): the phone's answer now.
        if sent == nil { giveUp(id) }
    }

    /// One quiet question while the cloud is failing, at most one at a time: an answer marks it
    /// working again and is dropped (`received`); none in time counts as one more failure.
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

    /// Ends a cloud wait with the phone's answer.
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
        // The account's AI choice, never an answer to show.
        if answer.kind == TeamAnswer.consentKind { return receivedChoice(answer) }
        // The quiet try's answer: the cloud works again; nothing shows.
        if answer.inReplyTo == quietTry {
            quietTry = nil
            cloudHealth.noteSuccess()
            return
        }
        // Only an answer to a question this device asked and still waits for (§18), under the
        // consent it was asked with.
        guard let wait = waiting[answer.inReplyTo] else { return }
        // Blocked or untrusted since it was asked: the answer is dropped, the phone's line shows.
        guard !isClosed, aiAnswersOn else { return giveUp(answer.inReplyTo) }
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
        var shown = TeamEntry(role: .assistant, text: answer.text, places: place, report: report, layer: 2, ai: answer.ai)
        // The bot's own unavailable line is a status line too: no caption under it.
        if !answer.ai, isUnavailableLine(answer.text) { shown.status = true }
        shown.evidence = answer.evidence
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
            let blockedOffer = isBlockedOffer(entry, blocked: blocked)
            var message = ChatMessage(
                id: entry.id, sender: entry.role == .me ? me : team, isOwn: entry.role == .me, text: shownText(entry, blocked: blocked), date: entry.date
            )
            // A place the cloud named shows only while Plain Team's key is the shipped one; the
            // phone's own places are the app's (§6.2). The label shows whatever the trust.
            let fromCloud = entry.layer == 2
            message.team = ChatTeamMark(
                // No caption under a status line (the unavailable and blocked lines, or an offer
                // shown as the blocked line): only answers carry one.
                byline: entry.role != .assistant || entry.status == true || blockedOffer ? nil : entry.ai == true ? .ai : .automatic,
                places: fromCloud && !isTrusted ? [] : HelpPlace.distinctCards(entry.places.compactMap(HelpPlace.init(id:))),
                // Not trusted: a report not sent yet is not offered; it stays in the log as it was
                // written, and shows again once Plain Team can be reached safely. One sent shows.
                report: (isTrusted && !blocked) || entry.reportState == .sent ? entry.report : nil,
                reportState: entry.reportState, reportFailed: entry.reportFailed == true, reportLine: entry.report.map { ($0.facts ?? facts).line },
                device: entry.device, aiCard: entry.aiCard, isLocal: true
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

    /// An offer of Send to Abe shown before a block says how to send it now, without its card.
    private func isBlockedOffer(_ entry: TeamEntry, blocked: Bool) -> Bool { blocked && entry.report != nil && entry.reportState != .sent }

    /// The words an entry shows.
    private func shownText(_ entry: TeamEntry, blocked: Bool) -> String {
        isBlockedOffer(entry, blocked: blocked) ? line(.blocked, entry.report?.facts?.lang ?? HelpText.language(of: entry.text)) : entry.text
    }

    // MARK: Reporting an answer (docs/messages-moderation.md §5.1, team-report)

    /// Plain Team's answers as this chat shows them, for the report sheet: the AI's, the phone's
    /// own and its status lines alike. Never the person's questions, nor the card that asks about
    /// Plain's AI (it answers nothing, and its state is the person's own).
    public func shownAnswers() -> [ReportedAnswer] {
        let blocked = transport.isBlocked()
        return entries.compactMap { entry in
            guard entry.role == .assistant, entry.aiCard == nil, entry.consent == nil else { return nil }
            // As its caption reads: "AI" only where the chat says so.
            let answer = ReportedAnswer(
                id: entry.id.uuidString.lowercased(), text: shownText(entry, blocked: blocked),
                ai: entry.ai == true && entry.status != true && !isBlockedOffer(entry, blocked: blocked), shownAt: entry.date, evidence: entry.evidence
            )
            return answer.text.isEmpty ? nil : answer
        }
    }

    /// Returns when the log on disk has been read, or the chat ended (at most 5 s): a report asked
    /// for at once still lists what the chat is about to show.
    public func whenLoaded() async {
        for _ in 0..<100 where !isLoaded && !isClosed {
            guard (try? await Task.sleep(for: .milliseconds(50))) != nil else { return }
        }
    }

    /// The same for a chat held open for days, asked each time Plain comes to the front.
    public func expireEvidence(now: Date = Date()) {
        guard entries.contains(where: { $0.evidence != nil && now.timeIntervalSince($0.date) >= TeamLogEvidence.keep }) else { return }
        dropOldEvidence(now: now)
        save()
    }

    /// Envelopes past their 30 days go, as other messages' do.
    private func dropOldEvidence(now: Date = Date()) {
        for i in entries.indices where entries[i].evidence != nil && now.timeIntervalSince(entries[i].date) >= TeamLogEvidence.keep {
            entries[i].evidence = nil
        }
    }

    // MARK: The list's row

    /// The newest words of this chat's own entries, for its row in the Messages list.
    public var latest: TeamLatestLine? { TeamLatestLine(entries) }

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
        // The last folded line stays: it is the way back to the card (Codex r1).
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

/// What Plain Team's row in the Messages list says of the help log: its questions and answers never
/// are messages of the chat, so the engine's row does not know them (team-first-answer, 2026-12-21).
nonisolated public struct TeamLatestLine: Hashable, Sendable {
    public var text: String
    public var date: Date
    public var isOwn: Bool

    /// Nil with no words: the AI card and its folded line are not messages.
    init?(_ entries: [TeamEntry]) {
        guard let last = entries.last(where: { !$0.text.isEmpty }) else { return nil }
        // The article's paragraphs on the row's one line.
        text = last.text.split(whereSeparator: \.isNewline).joined(separator: " ")
        date = last.date
        isOwn = last.role == .me
    }

    /// From the log's bytes (`TeamLogStore.peek`), for a chat not opened in this run.
    public init?(log: Data) {
        guard let file = try? JSONDecoder().decode(TeamLogFile.self, from: log) else { return nil }
        self.init(file.entries)
    }
}

/// The help chat's words (docs/ui-reference.md: every string earns its place).
nonisolated public enum TeamWording {
    public static let automaticAnswers = String(localized: "Automatic answers")
    public static let answersWithAI = String(localized: "Answers with AI")
    /// Under each run of automatic answers made on the phone.
    public static let automatic = String(localized: "Automatic")
    /// Under each run of answers the AI wrote (owner, 2026-12-10).
    public static let ai = String(localized: "AI")
    public static let composerPlaceholder = String(localized: "Ask about Plain…")
    /// The report card's button and title: the team, never a person's name (owner, 2026-12-17).
    public static let sendToTeam = String(localized: "Send to the Team")
    public static let edit = String(localized: "Edit")
    public static let sending = String(localized: "Sending…")
    public static let sent = String(localized: "Sent")
    public static let open = String(localized: "Open")
    public static let reportTitle = String(localized: "Send to the Team")

    // Device details on request (docs/research/team-assistant-next.md §2). The ask lines are in
    // Plain Team's casual voice (owner, 2026-12-10); the card under them shows every detail that
    // would go. Plain Team's server holds the same ask lines (tools/plain-friends/assist/device.go,
    // deviceAskLines); its test reads them here.
    public static let share = String(localized: "Share")
    public static let notNow = String(localized: "Not Now")
    public static let shared = String(localized: "Shared")
    public static let notShared = String(localized: "Not shared")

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

    /// The device card's note under its details (A8; owner-approved 2026-12-20): where they go.
    public static func deviceNote(lang: String) -> String {
        lang == "es" ? "Va a la IA de Plain para las respuestas de hoy." : "Goes to Plain's AI for today's answers."
    }

    /// The AI card's words, in the first question's language (team-ai-consent; owner's direction,
    /// 2026-12-20, #35; words approved by him the same day).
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

    /// Plain Team's AI answers' own label while Plain Team's key is not the shipped one: under each
    /// of its messages that would otherwise carry none (and so read as the team's) (lead, 2026-12-16).
    public static let notVerified = String(localized: "Not verified")

}
