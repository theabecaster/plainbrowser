import Foundation
import MessagesCore

public enum NotificationDecision: Equatable, Sendable {
    /// Not a Messages push this build knows (the owner's report push, a future kind): shown as sent.
    case untouched
    case show(NotificationPlan)
    /// A filtered clear push (entitlement only): remove the thread's rows with `s` ≤ `through`,
    /// apply the badge, show nothing.
    case clear(thread: String, through: UInt64)
    /// A filtered unsend push: remove the thread's rows that show `seq`; `rebuild` takes their
    /// place, passive and silent.
    case unsend(thread: String, seq: UInt64, rebuild: NotificationPlan?)
    /// A filtered push that fails a step: change nothing, show nothing.
    case nothing
    case request(RequestRow)
    /// This device signed out: a push the server sent before it learned of it. Badge 0, quiet,
    /// nothing of the account shown.
    case signedOut
}

public struct RequestRow: Equatable, Sendable {
    public var body: String
    public var requester: ID16
    public var conversation: ID16

    public init(body: String, requester: ID16, conversation: ID16) {
        self.body = body
        self.requester = requester
        self.conversation = conversation
    }
}

/// The extension's procedure (protocol §8 "Opening in the NSE"), without UserNotifications: it
/// reads the shared Keychain and the trust snapshot, opens the envelope and composes the plan. It
/// writes nothing, anywhere.
public struct NotificationProcessor: Sendable {
    /// One row of this device's own queue; nil on any failure.
    public typealias Fetch = @Sendable (_ q: UInt64) async -> Wire.EnvelopeRow?

    let secrets: any SecretStore
    let files: MessagesSharedFiles
    let fetch: Fetch
    let nowMs: @Sendable () -> UInt64
    let snapshotCache: SnapshotCache?

    public init(
        secrets: any SecretStore, files: MessagesSharedFiles, fetch: @escaping Fetch,
        nowMs: @escaping @Sendable () -> UInt64 = { UInt64(max(0, Date().timeIntervalSince1970 * 1000)) },
        snapshotCache: SnapshotCache? = nil
    ) {
        self.secrets = secrets
        self.files = files
        self.fetch = fetch
        self.nowMs = nowMs
        self.snapshotCache = snapshotCache
    }

    /// `p` of the payload (wire §13), or nil when the push carries none or it does not parse.
    public static func info(userInfo: [AnyHashable: Any]) -> Wire.PushPayload.Info? {
        guard let p = userInfo["p"], JSONSerialization.isValidJSONObject(p),
              let data = try? JSONSerialization.data(withJSONObject: p)
        else { return nil }
        return try? Wire.decode(Wire.PushPayload.Info.self, from: data)
    }

    enum SharedSessionGate: Equatable {
        case active(MessagesSessionFile)
        case signedOut
        case refused
    }

    /// Unreadable or exhausted `Messages/session`, and an applicable or unreadable
    /// `Messages/sign-out`, count as signed out. `Messages/sign-out` is read before the
    /// ended-session shortcut.
    func activeSessionGate() -> SharedSessionGate {
        let session: MessagesSessionFile
        switch MessagesSessionFile.readThreeWay(files.session) {
        case .present(let file):
            if file.isGenerationExhausted {
                return .signedOut
            }
            session = file
        case .absent:
            switch MessagesSignOutMark.readThreeWay(files.signOutMark) {
            case .absent:
                return .refused
            case .present, .unreadable:
                return .signedOut
            }
        case .unreadable:
            return .signedOut
        }
        guard session.signedIn else { return .signedOut }
        switch MessagesSignOutMark.readThreeWay(files.signOutMark) {
        case .absent:
            break
        case .unreadable:
            return .signedOut
        case .present(let mark):
            switch secrets.readThreeWay(.session) {
            case .present(let raw):
                guard let id = AccountLifecycle.tokenID(of: raw) else { return .signedOut }
                if mark.applies(to: session, tokenID: id) { return .signedOut }
            case .absent, .unreadable:
                return .signedOut
            }
        }
        if session.ended != nil { return .refused }
        switch MessagesSessionEndMark.readThreeWay(files.sessionEndMark) {
        case .absent:
            return .active(session)
        case .unreadable:
            return .refused
        case .present(let mark):
            switch secrets.readThreeWay(.session) {
            case .present(let raw):
                return mark.applies(to: session, token: raw) ? .refused : .active(session)
            case .absent:
                return .signedOut
            case .unreadable:
                return .refused
            }
        }
    }

    var isSessionSignedOut: Bool {
        activeSessionGate() == .signedOut
    }

    public func decide(userInfo: [AnyHashable: Any], presentation: PushPresentation) async -> NotificationDecision {
        guard let info = Self.info(userInfo: userInfo) else {
            if NotificationChoices.isAccountUpdate(category: "", userInfo: userInfo), isSessionSignedOut {
                return .signedOut
            }
            return .untouched
        }
        let filtered = info.k == .clear || info.k == .unsend
        let failure: NotificationDecision = filtered ? .nothing : .show(.generic)

        // Before touching friend requests or fetching any queue row: a session that is signed out,
        // ended or unreadable never fetches or reveals account content.
        switch activeSessionGate() {
        case .signedOut:
            return .signedOut
        case .refused:
            return info.k == .request ? .untouched : failure
        case .active:
            break
        }
        if info.k == .request { return request(info) }

        // The envelope first. The trust state is read after the fetch, so a block, a revocation or
        // a mute published while the network was slow is what the push is judged by.
        var envelope: (prekeyID: ID16, sealed: SealedEnvelope)?
        if info.k != .clear {
            if let inline = try? info.envelope() {
                envelope = inline
            } else if let q = info.f, let row = await fetch(q), let id = try? row.prekey(), let s = try? row.sealed() {
                envelope = (id, s)
            } else {
                return failure
            }
        }

        let session: MessagesSessionFile
        switch activeSessionGate() {
        case .signedOut:
            return .signedOut
        case .refused:
            return failure
        case .active(let active):
            session = active
        }
        guard let snapshot = files.snapshot(secrets: secrets, session: session, cache: snapshotCache),
              let pushSecret = try? secrets.read(.pushSecret)
        else { return failure }

        guard let (prekeyID, sealed) = envelope else {
            // A clear push has no envelope: the conversation is the one whose ref, recomputed here,
            // equals `r`.
            guard NSEOpening.conversation(forRef: info.r, snapshot: snapshot, pushSecret: pushSecret) != nil else { return .nothing }
            return .clear(thread: info.r, through: info.rs)
        }
        let kind: NSEOpening.PushKind = switch info.k {
        case .messages: .messages
        case .mentions: .mentions
        default: .unsend
        }
        let now = nowMs()
        let outcome = NSEOpening.open(
            sealed, kind: kind, ref: info.r, rs: info.rs, prekey: try? secrets.prekey(prekeyID), snapshot: snapshot,
            pushSecret: pushSecret, nowMs: now
        )
        switch outcome {
        case .nothing:
            return .nothing
        case .unsend(let conversation, _, let targetSeq, let rebuild):
            // Found by the decrypted target's place, not the push's plain `s`: a server that names
            // another seq never takes a different message's row away.
            return .unsend(
                thread: info.r, seq: targetSeq,
                rebuild: rebuild.flatMap { NotificationComposer.rebuilt(previous: $0, conversation: conversation, snapshot: snapshot) }
            )
        case .show, .generic:
            return .show(NotificationComposer.plan(info: info, presentation: presentation, outcome: outcome, snapshot: snapshot, nowMs: now))
        }
    }
}

extension NotificationProcessor {
    /// A friend request (kind `r`), opened with this device's push secret. A name only when the
    /// snapshot already knows the person; nothing when they are blocked here; the generic words
    /// when the push cannot be opened. The request's message is never read.
    func request(_ info: Wire.PushPayload.Info) -> NotificationDecision {
        guard let sealed = info.h?.data, let pushSecret = try? secrets.read(.pushSecret),
              let opened = RequestPushSeal.open(sealed, pushSecret: pushSecret)
        else { return .untouched }
        let snapshot = MessagesSessionFile.read(files.session).flatMap { files.snapshot(secrets: secrets, session: $0, cache: snapshotCache) }
        let contact = snapshot?.contact(opened.account)
        if contact?.blocked == true { return .nothing }
        return .request(RequestRow(
            body: NotificationChoices.requestBody(name: contact?.name, handle: opened.handle),
            requester: opened.account, conversation: opened.conversation
        ))
    }

    /// The current session token, only while `before` is still the active signed-in session.
    func validatedSessionToken(for before: MessagesSessionFile?) -> Data? {
        guard let before, !before.isGenerationExhausted,
              case .active(let current) = activeSessionGate(),
              current == before,
              case .present(let raw) = secrets.readThreeWay(.session)
        else { return nil }
        return raw
    }

    /// The plan still stands after a wait, checked again just before any row shows: the same
    /// session (account, device and generation) is signed in, the chat is still in its snapshot,
    /// its sender is a contact who is not blocked, and nothing hidden there since would show. Read
    /// fresh from the shared files.
    public func stillShows(_ plan: NotificationPlan, session before: MessagesSessionFile?) -> Bool {
        guard let conversation = plan.conversation, let sender = plan.sender,
              case .active(let session) = activeSessionGate(),
              let before, session == before, let snapshot = files.snapshot(secrets: secrets, session: session, cache: snapshotCache),
              let chat = snapshot.conversation(conversation), let contact = snapshot.contact(sender.accountID), !contact.blocked
        else { return false }
        // The sweeps' rule.
        return !NotificationRows.reveals(NotificationRows.Made(plan), under: NotificationRows.Hiding(chat))
    }
}

/// The extension's one network call for a push's envelope, with the shared session token (wire §6).
/// It never acknowledges and never retries.
public enum QueueRowFetch {
    /// `Plain-Client` (wire §3): `ios/<CFBundleVersion>/<protocol version>`. The extension's build
    /// number is the app's.
    public static func clientHeader(bundle: Bundle = .main) -> String {
        let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"
        return "ios/\(build)/\(MessagesRules.protocolVersion)"
    }

    public static func live(api: URL, secrets: any SecretStore, session: URLSession = .shared) -> NotificationProcessor.Fetch {
        let client = clientHeader()
        return { q in
            guard let token = try? secrets.read(.session) else { return nil }
            var request = URLRequest(url: api.appending(path: "v1/queue/rows/\(q)"))
            request.timeoutInterval = NotificationChoices.fetchTimeout
            request.cachePolicy = .reloadIgnoringLocalCacheData
            request.setValue("Bearer " + Base64URL.encode(token), forHTTPHeaderField: "Authorization")
            request.setValue(client, forHTTPHeaderField: "Plain-Client")
            guard let (data, response) = try? await session.data(for: request),
                  (response as? HTTPURLResponse)?.statusCode == 200
            else { return nil }
            return try? Wire.decode(Wire.EnvelopeRow.self, from: data)
        }
    }
}

public struct DeliveredRow: Equatable, Sendable {
    public var identifier: String
    public var thread: String
    /// `p.s` of the row's payload: the seq it shows.
    public var seq: UInt64?

    public init(identifier: String, thread: String, seq: UInt64?) {
        self.identifier = identifier
        self.thread = thread
        self.seq = seq
    }
}

public enum NotificationRows {
    /// Rows of `thread` with `s` ≤ `through`. A row without a readable `s` stays: it may be a newer
    /// message.
    public static func read(_ rows: [DeliveredRow], thread: String, through: UInt64) -> [String] {
        rows.filter { $0.thread == thread && ($0.seq.map { $0 <= through } ?? false) }.map(\.identifier)
    }

    /// Which chats' delivered rows go now, of those whose unread count just went to zero (`read`).
    /// One read with its chat out of sight and the engine not caught up waits in `owed`: a newer
    /// message may have its row there and not be in the count yet. Caught up, it goes if nothing in
    /// it is unread.
    static func cleared(read: [String], owed: inout Set<String>, unread: [String: Int], connected: Bool, isVisible: (String) -> Bool) -> [String] {
        owed.formUnion(read)
        let now = owed.filter { connected || isVisible($0) }
        owed.subtract(now)
        return now.filter { unread[$0] == 0 }
    }

    /// A row without an asker (the extension could not open it) goes only once no request waits at
    /// all.
    public static func requestAnswered(requester: String?, asking: Set<String>) -> Bool {
        guard let requester else { return asking.isEmpty }
        return !asking.contains(requester.lowercased())
    }

    /// What a chat hides now: Hide Media, and its messages marked hidden (client ids).
    public struct Hiding: Equatable, Sendable {
        public var media: Bool
        public var marks: Set<ID16>
        /// A message here is marked hidden, even when `marks` cannot name it (a snapshot from
        /// before the ids were written).
        public var marked: Bool
        public init(media: Bool, marks: Set<ID16>, marked: Bool = false) {
            self.media = media
            self.marks = marks
            self.marked = marked || !marks.isEmpty
        }
        public init(_ chat: TrustSnapshot.Conversation) {
            self.init(media: chat.hidesMedia, marks: chat.hiddenMessages, marked: chat.hasHidden)
        }
        public var any: Bool { media || marked }
    }

    /// What a shown row was made with, kept in its `userInfo` under `key`: enough to judge again
    /// whether it shows what its chat hides now (docs/decisions.md, "Hidden messages: delivered
    /// notifications").
    public struct Made: Equatable, Sendable {
        public static let key = "h"
        public var messageID: ID16?
        /// Who sent that message. Nil on a row from an older build, and on one that shows no
        /// message of its own (`NotificationPlan.isMessage`).
        public var sender: ID16?
        public var carriesMedia = false
        public var hidingMedia = false
        public var hidden = false
        public var rebuilt = false

        public init(
            messageID: ID16? = nil, sender: ID16? = nil, carriesMedia: Bool = false, hidingMedia: Bool = false, hidden: Bool = false,
            rebuilt: Bool = false
        ) {
            self.messageID = messageID
            self.sender = sender
            self.carriesMedia = carriesMedia
            self.hidingMedia = hidingMedia
            self.hidden = hidden
            self.rebuilt = rebuilt
        }

        public init(_ plan: NotificationPlan) {
            self.init(
                messageID: plan.messageID, sender: plan.isMessage ? plan.sender?.accountID : nil, carriesMedia: plan.carriesMedia,
                hidingMedia: plan.madeHidingMedia,
                hidden: plan.madeHidden, rebuilt: plan.shownSeq != nil
            )
        }

        /// Property-list values only, as `userInfo` must hold.
        public var userInfo: [String: Any] {
            var d: [String: Any] = ["c": carriesMedia, "hm": hidingMedia, "hd": hidden, "rb": rebuilt]
            if let messageID { d["m"] = messageID.uuidString }
            if let sender { d["s"] = sender.uuidString }
            return d
        }

        /// Nil when the row carries none (a row from an older build) or it does not parse.
        public init?(userInfo: [AnyHashable: Any]) {
            guard let d = userInfo[Self.key] as? [String: Any], let c = d["c"] as? Bool, let hm = d["hm"] as? Bool,
                  let hd = d["hd"] as? Bool, let rb = d["rb"] as? Bool
            else { return nil }
            var id: ID16?
            if let m = d["m"] {
                guard let s = m as? String, let parsed = ID16(uuidString: s.lowercased()) else { return nil }
                id = parsed
            }
            self.init(
                messageID: id, sender: (d["s"] as? String).flatMap { ID16(uuidString: $0.lowercased()) },
                carriesMedia: c, hidingMedia: hm, hidden: hd, rebuilt: rb
            )
        }
    }

    /// The row shows something its chat hides now: media made before Hide Media went on, a message
    /// made before its Hide, a row rebuilt from a message that may be a hidden one. A row that
    /// cannot say what it shows (`made` nil) counts in a chat that hides anything.
    public static func reveals(_ made: Made?, under hiding: Hiding) -> Bool {
        guard let made else { return hiding.any }
        if hiding.media, made.carriesMedia, !made.hidingMedia { return true }
        if let id = made.messageID, hiding.marks.contains(id), !made.hidden { return true }
        if made.rebuilt, hiding.any { return true }
        return false
    }

    /// A delivered message row, read for a sweep.
    public struct Shown: Sendable {
        public var identifier: String
        public var conversation: ID16?
        public var made: Made?
        public init(identifier: String, conversation: ID16?, made: Made?) {
            self.identifier = identifier
            self.conversation = conversation
            self.made = made
        }
    }

    /// No snapshot: no chat, so with `complete` every row that shows a message goes.
    public static func chats(in snapshot: TrustSnapshot?) -> [ID16: Hiding] {
        Dictionary((snapshot?.conversations ?? []).map { ($0.id, Hiding($0)) }, uniquingKeysWith: { a, _ in a })
    }

    /// The rows to remove. `complete`: `chats` is the whole truth (the extension's snapshot, which
    /// leaves out chats past its size limit), so a message row of a missing chat goes too.
    /// Otherwise (the app's list, which may still be loading) a missing chat is left alone.
    public static func revealing(_ rows: [Shown], chats: [ID16: Hiding], complete: Bool = false) -> [String] {
        rows.compactMap { row in
            guard let c = row.conversation else { return nil }
            if let hiding = chats[c] { return reveals(row.made, under: hiding) ? row.identifier : nil }
            return complete && (row.made.map { $0.messageID != nil || $0.rebuilt } ?? true) ? row.identifier : nil
        }
    }

    public static func showing(_ rows: [DeliveredRow], thread: String, seq: UInt64) -> [String] {
        rows.filter { $0.thread == thread && $0.seq == seq }.map(\.identifier)
    }
}

/// The push secret (protocol §4): 32 random bytes in the shared Keychain group, made at the first
/// registration and sent with the token. Sign Out deletes it.
public enum PushSecret {
    public static func ensure(in secrets: any SecretStore) throws -> Data {
        if let existing = try secrets.read(.pushSecret), existing.count == 32 { return existing }
        let made = Crypto.random32()
        try secrets.write(.pushSecret, made)
        return made
    }
}
