import Foundation

// Plain Team, every account's first friend and Plain's help in a chat
// (docs/research/team-friend-design.md; owner decisions of 2026-12-09 at its top).
extension FixedChoices {
    /// The Plain Team account a server runs, and its account key: the trust anchor of §6.2. A
    /// card, a place or a byline on a message is honoured only when the envelope's verified
    /// sender is this account and its pinned account key is this one; if the key ever differs,
    /// Plain Team's messages show as plain text and nothing is sent to it (fail closed). Empty
    /// until the lead creates the account on that server: then no account is Plain Team.
    public struct PlainTeamAnchor: Sendable, Equatable {
        /// Lowercase UUID.
        public let accountID: String
        /// The account's Ed25519 public key, base64url without padding (protocol §4).
        public let accountKey: String

        public init(accountID: String, accountKey: String) {
            self.accountID = accountID
            self.accountKey = accountKey
        }
    }

    /// Filled in by the lead once `plain.team` exists on each server (§13.2's rollout). Until then
    /// nil, and the chat with any account is an ordinary chat. Debug builds also take
    /// `-PlainTeamAnchor <server>:<account id>:<account key>` (`debugPlainTeam`).
    public static func plainTeam(for server: MessagesServer) -> PlainTeamAnchor? {
        #if DEBUG
        if let anchor = debugPlainTeam(for: server) { return anchor }
        #endif
        switch server {
        case .dev: return nil
        case .prod: return prodPlainTeam
        }
    }

    /// Production's `@plain.team` (lead, 2026-12-16: Plain Team launches with production's
    /// account). Both values are public: the account's id and its account public key. Empty until
    /// the account is made; then exactly these two lines change, and `PlainTeamAnchorTests` checks
    /// both are set and well-formed.
    static let prodPlainTeamAccountID = "ea0eb3ad-3552-4607-8a0c-bb7ae0433c0e"
    static let prodPlainTeamAccountKey = "YwKC1ivrXtcWPMjZ-tYjfyfkRn2mFRGcsNoob-3l8_g"

    /// Production's anchor once both values are set, else none (no account is Plain Team).
    static var prodPlainTeam: PlainTeamAnchor? {
        prodPlainTeamAccountID.isEmpty || prodPlainTeamAccountKey.isEmpty
            ? nil : PlainTeamAnchor(accountID: prodPlainTeamAccountID, accountKey: prodPlainTeamAccountKey)
    }

    /// Whether an anchor is well-formed: a lowercase UUID, and an Ed25519 public key in base64url
    /// without padding (43 characters, 32 bytes).
    public static func isWellFormed(_ anchor: PlainTeamAnchor) -> Bool {
        guard UUID(uuidString: anchor.accountID) != nil, anchor.accountID == anchor.accountID.lowercased() else { return false }
        let key = anchor.accountKey
        guard key.count == 43, key.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }) else { return false }
        var base64 = key.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        base64 += "="
        return Data(base64Encoded: base64)?.count == 32
    }

    #if DEBUG
    /// Debug's anchor for an end-to-end run (build/plain-team-e2e/plan.md): `-PlainTeamAnchor
    /// dev:<account id>:<account key>`. The id and key belong to the server's Plain Team account,
    /// which may be made anew, so they come from the run, never from the source. A wrong key here
    /// is how a run checks that the app fails closed (§6.2). Another server's anchor is ignored.
    public static func debugPlainTeam(
        for server: MessagesServer, arguments: [String] = ProcessInfo.processInfo.arguments
    ) -> PlainTeamAnchor? {
        guard let i = arguments.firstIndex(of: "-PlainTeamAnchor"), i + 1 < arguments.count else { return nil }
        let parts = arguments[i + 1].split(separator: ":", maxSplits: 2).map(String.init)
        guard parts.count == 3, parts[0] == server.rawValue, UUID(uuidString: parts[1]) != nil, !parts[2].isEmpty else { return nil }
        return PlainTeamAnchor(accountID: parts[1].lowercased(), accountKey: parts[2])
    }
    #endif

    /// How long a cloud answer may take before the answer from the help on the phone shows
    /// instead (§1: first words within 3 s is the bar). 9 s since b91 (lead, 2026-12-16): the
    /// moderation of a slow question and of its reply, each with a second try, fit beside a slow
    /// model; the typing dots show all along. The bot's own deadline is 7.5 s after it starts on
    /// the question, and never past the question's expiry below.
    public static let teamCloudAnswerWait: Duration = .seconds(9)

    /// When cloud answers keep failing (lead, 2026-12-16): this many ran out of time within the
    /// window, and the phone answers at once until one works again. Two in ten minutes: one is a
    /// slow moment; two is a bot or provider that is down, and nobody should watch 9 s of dots
    /// for each question then.
    public static let teamCloudFailuresToSkip = 2
    public static let teamCloudFailingWindow: TimeInterval = 10 * 60

    /// How long an empty Plain Team chat shows its welcome's place as loading (lead, 2026-12-16):
    /// the bot greets within seconds of the friendship; a chat that stays empty past this gets no
    /// welcome (it was deleted and opened again), so the dots stop rather than promise one.
    public static let teamWelcomeWait: TimeInterval = 15

    /// What a question to the cloud may hold (§4.5): a help question is a sentence or two, and a
    /// cap keeps one person's paste from costing more than an answer.
    public static let teamQuestionMaxScalars = 500
    /// A report's subject and words (§9.6): the subject is the email's subject line; the words
    /// fit inside one message's text.
    public static let teamReportSubjectMaxScalars = 80
    public static let teamReportWordsMaxScalars = 2000
    /// A question to the cloud expires this long after it was sent (§4.5): the app has shown
    /// the phone's answer by then, so a later answer would be a second one.
    /// 8 s since b91 (5 s before): one second inside the wait, so an answer that comes in time is
    /// shown, and a later one is dropped by the bot itself. Older apps keep their own 5 s.
    public static let teamQuestionLifetime: TimeInterval = 8
    /// An answer as the chat showed it, sent for Abe to read (`team_log`): the phone's answers are a
    /// few sentences, and Plain Team refuses longer (team_chats.go, chatAnswerMax).
    public static let teamLogAnswerMaxScalars = 2000
    /// How many help-chat entries this phone keeps (the local help log, §10.1). Enough to scroll
    /// back through a long conversation; old answers belong to old builds anyway.
    public static let teamHelpLogLimit = 200

    /// The ids of the Plain Team chat's deletes this phone remembers as seen (review r28): one
    /// delete reaches it twice (settings record and sync), close together; more than this many
    /// deletes between the two is not a real case.
    public static let teamHelpEraseSeenLimit = 64
    /// The consent card's version (§10.5): a new wording asks again. 2 (2026-12-11): the card names
    /// who processes the questions ("Processed by <company>.", App Review 5.1.2(i)). A yes given on
    /// version 1 never saw that line, so it no longer counts: the person sees the new card once.
    /// 3 (2026-12-20, team-ai-consent): the card back after the AI-only days, when the bot implied a
    /// yes (card 2) for every question; those and the old card's yeses no longer count.
    public static let teamConsentCardVersion = 3
    /// How long a question waits for the account's AI choice from Plain Team (a `team_consent`
    /// "ask" sent when the chat opened on a device that does not know it) before the card shows:
    /// long enough for a round trip on a slow network, short enough that the question never
    /// seems lost. The typing dots show meanwhile.
    public static let teamConsentAskWait: Duration = .seconds(3)
    /// How often the chat reads `team_assist` from the account status (§8.6): a new provider
    /// needs no release, and an hour is quick enough for a change nobody expects daily.
    public static let teamAssistCheckInterval: TimeInterval = 3600
    /// A deletion notice the server took this long before Plain Team is blocked goes again, under
    /// a new id, after the unblock (docs/decisions.md, "Deleting the Plain Team chat deletes Plain
    /// Team's copy"). A block drops what is on its way and voids what still waits in Plain Team's
    /// queue, and the phone cannot see whether the bot read it first. Plain Team reads its queue
    /// in seconds; a day also covers a bot that was down for hours. The cost of a second notice
    /// is small: it deletes what Plain Team kept of the chat since the first, up to a day of it.
    public static let teamForgetUnsureAfter: TimeInterval = 24 * 60 * 60

    // MARK: Layer 1's decision (§4.3, §18); mirrored in scripts/help-eval.py.

    /// BM25's term saturation and length normalisation: the textbook values; the help is short
    /// and even, and the eval showed no gain from tuning them.
    public static let helpBM25K1 = 1.2
    public static let helpBM25B = 0.75
    /// Field weights: a title names the thing, keys are the words people use for it, the body
    /// explains. Repeating a field that many times is how BM25 weighs it.
    public static let helpTitleWeight = 2
    public static let helpKeysWeight = 3
    public static let helpBodyWeight = 1
    /// How close the question is to one an article already names (its titles, keys and asks), from
    /// 0 to 1 (the same words): a search word weighs its idf, a stop word this. BM25 alone tied
    /// "open a private tab" between private tabs and leaving them (team-first-answer, 2026-12-21).
    public static let helpAskStopWeight = 0.4
    /// The score is multiplied by (1 + this x closeness squared) / (1 + this / 2). Tuned on
    /// questions the help never lists: 648 of 972 answered right at once, 497 before.
    public static let helpAskBoost = 3.0
    /// Up to this much is added, from `helpAskFloor` (none) to the same words (all): "What can
    /// Plain do?" is all stop words, and still a question the help lists.
    public static let helpAskBonus = 4.0
    public static let helpAskFloor = 0.6
    /// A sentence of an answer ("It blocks ads and trackers") that holds the whole question is this
    /// close, less by the weight it lacks; only for a question of two search words or more.
    public static let helpAnswerShare = 0.7
    public static let helpAnswerMinWords = 2
    /// A troubleshooting flow gives way to an article as close.
    public static let helpFixWeight = 0.8
    /// Asked how or where, with no negation: an article on something broken gives way to one on
    /// how it works ("How do I send a message?" is not "A message didn't send").
    public static let helpHowWeight = 0.65
    public static let helpHowKinds: Set<HelpArticle.Kind> = [.problem, .fix]
    public static let helpHowPhrases = ["how do i", "how can i", "how to", "how do you", "where is", "where are", "where do i", "como", "donde"]
    public static let helpNegations: Set<String> = ["not", "no", "cant", "wont", "dont", "doesnt", "didnt", "isnt", "nunca", "never"]
    /// A Spanish question is searched by stems ("borro" and "borrar" are one word): the first of
    /// these endings goes from words this long, if this much is left. Never "e": "soporte"
    /// (support) is not "no soporto más".
    public static let helpSpanishEndings = ["ar", "ir", "as", "os", "o", "a"]
    public static let helpStemMinLength = 5
    public static let helpStemKeep = 3
    /// A clear match: the top article's score at least this, and ahead of the second by
    /// `helpClearLead` of its own score. Tuned on the eval so a wrong article is stated as the
    /// answer at most 1 % (0 of 147 on 2026-12-09).
    public static let helpClearScore = 6.0
    public static let helpClearLead = 0.15
    /// A likely match (the `mightBe` line, "Could be this one:"): at least this, but not clear.
    public static let helpLikelyScore = 3.5
    /// Two close matches: the second at least this share of the top (and likely itself): the
    /// chat asks which, with both cards.
    public static let helpCloseRatio = 0.85
    /// Small talk only when at most this many of the message's words are outside its phrases,
    /// and none of them is a word of the help: "thanks!" is small talk, "thanks, video is
    /// broken" a question.
    public static let helpSmalltalkExtraWords = 3
    /// Words that never make small talk a question ("thank you so much", "hi again").
    public static let helpSmalltalkFiller: Set<String> = [
        "app", "much", "lot", "again", "ok", "okay", "great", "cool", "man", "guy", "bro", "there", "anyway", "mucha", "mucho",
        "otra", "vez", "vale", "bueno",
    ]
    /// With a problem phrase, only these kinds of article may answer ("my password won't
    /// autofill" is the passwords article, never AutoFill's card steps); anything else gets the
    /// report card.
    public static let helpProblemKinds: Set<HelpArticle.Kind> = [.problem, .absent, .fix]
    /// A feature Plain lacks ("Plain doesn't …") scoring at least this share of a feature it has
    /// makes the chat ask which: "Can you save passwords?" must never read as yes.
    public static let helpAbsentRatio = 0.85
    /// With an @handle in the message, these words ask for someone else's details: not sure on
    /// the phone (the bot's off-topic line, `OTHER_DATA_WORDS`).
    public static let helpOtherDataWords: Set<String> = [
        "email", "mail", "correo", "phone", "number", "numero", "telefono", "address", "direccion", "password", "contrasena",
        "location", "ubicacion", "live", "vive", "ip", "real", "birthday",
    ]
    /// A trailing "s" is trimmed from words this long or longer ("tabs" is "tab", "bus" stays).
    public static let helpPluralMinLength = 4
}
