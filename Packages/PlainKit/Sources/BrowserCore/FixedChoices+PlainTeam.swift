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
    /// nil, and the chat with any account is an ordinary chat.
    public static func plainTeam(for server: MessagesServer) -> PlainTeamAnchor? {
        switch server {
        case .dev: nil
        case .prod: nil
        }
    }

    /// How long a cloud answer may take before the answer from the help on the phone shows
    /// instead (§1: first words within 3 s is the bar; past 6 s the person is waiting on a spinner
    /// for something the phone already knows). The bot's own deadline is 4.5 s.
    public static let teamCloudAnswerWait: Duration = .seconds(6)

    /// What a question to the cloud may hold (§4.5): a help question is a sentence or two, and a
    /// cap keeps one person's paste from costing more than an answer.
    public static let teamQuestionMaxScalars = 500
    /// A report's subject and words (§9.6): the subject is the email's subject line; the words
    /// fit inside one message's text.
    public static let teamReportSubjectMaxScalars = 80
    public static let teamReportWordsMaxScalars = 2000
    /// A question to the cloud expires this long after it was sent (§4.5): the app has shown
    /// the phone's answer by then, so a later answer would be a second one.
    public static let teamQuestionLifetime: TimeInterval = 5
    /// An answer as the chat showed it, sent for Abe to read (`team_log`): the phone's answers are a
    /// few sentences, and Plain Team refuses longer (team_chats.go, chatAnswerMax).
    public static let teamLogAnswerMaxScalars = 2000
    /// How many help-chat entries this phone keeps (the local help log, §10.1). Enough to scroll
    /// back through a long conversation; old answers belong to old builds anyway.
    public static let teamHelpLogLimit = 200

    /// How long a delete of the Plain Team chat that came by the settings record waits for its
    /// `sync` (review r27): the server keeps queued envelopes 30 days (messages-protocol.md), so
    /// after 31 a sync with the same cutoff is a new delete and owes the erase again.
    public static let teamHelpEraseSyncWindowMs: UInt64 = 31 * 24 * 60 * 60 * 1000
    /// The consent card's version (§10.5): a new wording asks again. 2 (2026-12-11): the card names
    /// who processes the questions ("Processed by <company>.", App Review 5.1.2(i)). A yes given on
    /// version 1 never saw that line, so it no longer counts: the person sees the new card once.
    public static let teamConsentCardVersion = 2
    /// How often the chat reads `team_assist` from the account status (§8.6): the kill switch
    /// needs no release, and an hour is quick enough for a switch nobody expects to flip daily.
    public static let teamAssistCheckInterval: TimeInterval = 3600
    /// The longest processor name the consent card shows ("Processed by <company>."): a company's
    /// name on one small line. The server refuses a longer one (config ProcessorNameMax); the app
    /// treats one as no name at all, so the card never shows.
    public static let teamProcessorNameMaxScalars = 64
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
    public static let helpProblemKinds: Set<HelpArticle.Kind> = [.problem, .absent]
    /// A feature Plain lacks ("Plain doesn't …") scoring at least this share of a feature it has
    /// makes the chat ask which: "Can you save passwords?" must never read as yes.
    public static let helpAbsentRatio = 0.85
    /// With an @handle in the message, these words ask for someone else's details: off topic.
    public static let helpOtherDataWords: Set<String> = [
        "email", "mail", "correo", "phone", "number", "numero", "telefono", "address", "direccion", "password", "contrasena",
        "location", "ubicacion", "live", "vive", "ip", "real", "birthday",
    ]
    /// The off-topic line needs every clause of a message to be an impersonal request (owner: a
    /// person who may be in distress is never told "I only know Plain"), so a message is cut into
    /// clauses: at these marks unless a lower-case letter or a digit follows ("settings.autofill"
    /// and "3.5" stay whole; "poem.Everything" is cut; Codex r23). Mirrors `CLAUSE_MARKS`.
    public static let helpClauseMarks: Set<Unicode.Scalar> = [".", "!", "?", ";", ":", ",", "…", "-", "–", "—"]
    /// An off-topic request may name at most this many things past its phrase, each a
    /// `helpObjectNouns` word ("write me a poem about the ocean"); anything else is unclassified
    /// text, so not sure (lead's rulings on Codex r23, r25). Mirrors `OBJECT_WORDS`.
    public static let helpObjectWords = 2
    /// The only words an off-topic clause may hold besides its phrase and object (folded):
    /// politeness, a greeting, "can you". Never the search stop words: "can't take this anymore"
    /// and "ya no más" are all stop words (Codex r24). Mirrors `REQUEST_WRAPPERS`.
    public static let helpRequestWrappers: Set<String> = [
        "a", "an", "the", "please", "pls", "plz", "can", "could", "would", "will", "you", "u", "hey", "hi",
        "hello", "ok", "okay", "also", "and", "then", "another", "some", "one", "thanks", "thank", "thx",
        "un", "una", "el", "la", "los", "las", "por", "favor", "porfa", "puede", "puedes", "podria", "podrias",
        "hola", "oye", "y", "luego", "tambien", "otro", "otra", "gracia",
    ]
    /// With an @handle, the words of a question about that person's details (folded). Mirrors
    /// `OTHER_DATA_FILLER`.
    public static let helpOtherDataFiller: Set<String> = [
        "what", "whats", "is", "are", "his", "her", "their", "of", "give", "tell",
        "cual", "es", "su", "sus", "de", "dame", "dime", "que",
    ]
    /// The things a request may name past its phrase (folded): a closed list, so a word of
    /// distress never fills the slot ("tell me a joke in despair", Codex r25). Mirrors
    /// `OBJECT_NOUNS`.
    public static let helpObjectNouns: Set<String> = [
        "poem", "story", "storie", "joke", "song", "essay", "letter", "haiku", "recipe", "cake", "lasagna", "pasta",
        "pizza", "cookie", "ocean", "sea", "autumn", "spring", "summer", "winter", "cat", "dog", "tab", "moon",
        "love", "friendship", "flower", "poema", "historia", "cuento", "chiste", "cancion", "ensayo", "carta", "receta", "pastel",
        "lasana", "galleta", "mar", "otono", "primavera", "verano", "invierno", "gato", "perro", "pestana", "luna", "amor",
        "amistad", "flore",
    ]
    /// A thing a request names follows one of these (folded): "a poem", "for lasagna", "de
    /// pastel". Mirrors `OBJECT_LEADS`.
    public static let helpObjectLeads: Set<String> = [
        "a", "an", "the", "for", "about", "on", "of", "in", "with",
        "un", "una", "unos", "unas", "el", "la", "los", "las", "de", "del", "sobre", "para", "con", "en",
    ]
    /// These cut a clause wherever they are. Mirrors `CLAUSE_ALWAYS`.
    public static let helpClauseAlways: Set<Unicode.Scalar> = ["\n", "¿", "¡"]
    /// A reason opens a clause of its own: "write me a poem because nothing matters" is about the
    /// person, never off topic. Folded. Mirrors `REASON_WORDS`.
    public static let helpReasonWords: Set<String> = ["because", "cause", "cuz", "coz", "porque"]
    /// A trailing "s" is trimmed from words this long or longer ("tabs" is "tab", "bus" stays).
    public static let helpPluralMinLength = 4
}
