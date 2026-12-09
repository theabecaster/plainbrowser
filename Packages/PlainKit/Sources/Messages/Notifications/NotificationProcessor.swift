import BrowserCore
import Foundation
import MessagesCore

/// What the Notification Service Extension does with one push.
public enum NotificationDecision: Equatable, Sendable {
    /// Not a Messages push this build knows (the owner's report push, a future kind): shown as sent.
    case untouched
    /// A message push: show this.
    case show(NotificationPlan)
    /// A filtered clear push (entitlement only): remove the thread's rows with `s` ≤ `through`,
    /// apply the badge, show nothing.
    case clear(thread: String, through: UInt64)
    /// A filtered unsend push: remove the thread's rows that show `seq`; when `rebuild` is given,
    /// put it in their place, passive and silent. Show nothing else.
    case unsend(thread: String, seq: UInt64, rebuild: NotificationPlan?)
    /// A filtered push that fails a step: change nothing, show nothing.
    case nothing
    /// A friend request: one quiet row with this text, which opens Add Friends.
    case request(RequestRow)
    /// This device signed out (the session file says so): a push the server sent before it
    /// learned of the sign-out. Badge 0, quiet, nothing of the account shown.
    case signedOut
}

/// A friend request's row, as plain values (kind `r`).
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
    /// Fetches one row of this device's own queue (`GET /v1/queue/rows/{q}`); nil on any failure.
    public typealias Fetch = @Sendable (_ q: UInt64) async -> Wire.EnvelopeRow?

    let secrets: any SecretStore
    let files: MessagesSharedFiles
    let fetch: Fetch
    let nowMs: @Sendable () -> UInt64

    public init(
        secrets: any SecretStore, files: MessagesSharedFiles, fetch: @escaping Fetch,
        nowMs: @escaping @Sendable () -> UInt64 = { UInt64(max(0, Date().timeIntervalSince1970 * 1000)) }
    ) {
        self.secrets = secrets
        self.files = files
        self.fetch = fetch
        self.nowMs = nowMs
    }

    /// `p` of the payload (wire §13), or nil when the push carries none or it does not parse.
    public static func info(userInfo: [AnyHashable: Any]) -> Wire.PushPayload.Info? {
        guard let p = userInfo["p"], JSONSerialization.isValidJSONObject(p),
              let data = try? JSONSerialization.data(withJSONObject: p)
        else { return nil }
        return try? Wire.decode(Wire.PushPayload.Info.self, from: data)
    }

    public func decide(userInfo: [AnyHashable: Any], presentation: PushPresentation) async -> NotificationDecision {
        guard let info = Self.info(userInfo: userInfo) else { return .untouched }
        // Signed out here, while the server had not heard yet (offline, or on its way): the push
        // belongs to an account that is gone from this device. Only an explicit "signed out"
        // counts; a file that cannot be read (before first unlock) is judged as before.
        if let session = MessagesSessionFile.read(files.session), !session.signedIn { return .signedOut }
        if info.k == .request { return request(info) }
        let filtered = info.k == .clear || info.k == .unsend
        let failure: NotificationDecision = filtered ? .nothing : .show(.generic)

        // The envelope first: in the push, or one fetch of its own queue row. The trust state is
        // read after the fetch, so a block, a revocation or a mute published while the network
        // was slow is what the push is judged by.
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

        guard let session = MessagesSessionFile.read(files.session), let snapshot = files.snapshot(secrets: secrets, session: session),
              let pushSecret = try? secrets.read(.pushSecret)
        else { return failure }

        guard let (prekeyID, sealed) = envelope else {
            // A clear push has no envelope: the conversation is the one whose ref, recomputed
            // here, equals `r`.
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
            // The rows to remove are found by the decrypted target's place, not the push's plain
            // `s`: a server that names another seq never takes a different message's row away.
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
    /// A friend request (kind `r`): who asks, opened with this device's push secret. A name only
    /// when the snapshot already knows the person; nothing when they are blocked here; the
    /// server's own words ("New friend request") when the push cannot be opened. The request's
    /// message is never read.
    func request(_ info: Wire.PushPayload.Info) -> NotificationDecision {
        guard let sealed = info.h?.data, let pushSecret = try? secrets.read(.pushSecret),
              let opened = RequestPushSeal.open(sealed, pushSecret: pushSecret)
        else { return .untouched }
        let snapshot = MessagesSessionFile.read(files.session).flatMap { files.snapshot(secrets: secrets, session: $0) }
        let contact = snapshot?.contact(opened.account)
        if contact?.blocked == true { return .nothing }
        return .request(RequestRow(
            body: NotificationChoices.requestBody(name: contact?.name, handle: opened.handle),
            requester: opened.account, conversation: opened.conversation
        ))
    }

    /// The plan still stands after a wait (the picture's fetch, the rows' read before an unsend's
    /// rebuild), checked again just before any row shows: the same session as when the push was
    /// opened (`before`: account, device and generation) is signed in, the chat is still in its
    /// snapshot, its sender is a contact who is not blocked, and nothing hidden there since would
    /// show (a media row made before Hide Media, a row rebuilt from a message that may be hidden).
    /// Read fresh from the shared files, as `decide` read them.
    public func stillShows(_ plan: NotificationPlan, session before: MessagesSessionFile?) -> Bool {
        guard let conversation = plan.conversation, let sender = plan.sender, let session = MessagesSessionFile.read(files.session),
              session.signedIn, let before, session == before, let snapshot = files.snapshot(secrets: secrets, session: session),
              let chat = snapshot.conversation(conversation), let contact = snapshot.contact(sender.accountID), !contact.blocked
        else { return false }
        // Hide Media turned on meanwhile: the row falls back to "New message".
        if chat.hidesMedia, plan.carriesMedia, !plan.madeHidingMedia { return false }
        // This message was hidden meanwhile.
        if let id = plan.messageID, chat.hiddenMessages.contains(id), !plan.madeHidden { return false }
        // A rebuilt row's message may be hidden now: the row goes instead.
        if plan.shownSeq != nil, chat.hidesMedia || chat.hasHidden { return false }
        return true
    }
}

/// The extension's one network call: `GET /v1/queue/rows/{q}` with the shared session token
/// (wire §6). It never acknowledges and never retries.
public enum QueueRowFetch {
    /// `Plain-Client` (wire §3): `ios/<CFBundleVersion>/<protocol version>`. The extension's
    /// build number is the app's (project.yml sets it for every target).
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

/// Which delivered rows a read or an unsend removes (notifications spec §5 "Clearing"). Pure.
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
    /// Rows of `thread` with `s` ≤ `through`. A row without a readable `s` stays: removing what
    /// cannot be judged could hide a newer message.
    public static func read(_ rows: [DeliveredRow], thread: String, through: UInt64) -> [String] {
        rows.filter { $0.thread == thread && ($0.seq.map { $0 <= through } ?? false) }.map(\.identifier)
    }

    /// A request row whose asker no longer waits. A row without an asker (the extension could
    /// not open it) goes only once no request waits at all.
    public static func requestAnswered(requester: String?, asking: Set<String>) -> Bool {
        guard let requester else { return asking.isEmpty }
        return !asking.contains(requester.lowercased())
    }

    /// What a chat hides: Hide Media, and the ids of its marked messages.
    public struct Hiding: Equatable, Codable, Sendable {
        public var media: Bool
        public var marks: Set<String>
        public init(media: Bool, marks: Set<String>) {
            self.media = media
            self.marks = marks
        }
    }

    /// Chats that hide more than they did (Hide Media turned on, a message newly marked), here or
    /// from another phone: their delivered rows go, as one may show what is now hidden (Codex
    /// code rounds 5 and 6). A chat never seen counts as hiding nothing: what it hides may be
    /// newer than a row delivered before Plain saw it.
    public static func hidingMore(before: [String: Hiding], now: [String: Hiding]) -> [String] {
        now.compactMap { id, hiding in
            let was = before[id] ?? Hiding(media: false, marks: [])
            return (hiding.media && !was.media) || !hiding.marks.isSubset(of: was.marks) ? id : nil
        }
    }

    /// A chat's delivered rows owed a sweep: what it began to hide, when, and when the
    /// extension's snapshot was first seen to hold that (nil: not yet).
    public struct Sweep: Equatable, Codable, Sendable {
        public var hiding: Hiding
        public var gained: Date
        public var confirmed: Date?

        /// Rows delivered up to this go: all of them until the snapshot holds the change, then
        /// those up to `messagesHiddenSweepSeconds` after.
        public func cutoff(now: Date) -> Date {
            confirmed.map { $0.addingTimeInterval(FixedChoices.messagesHiddenSweepSeconds) } ?? now
        }
    }

    /// What each chat hid at the last look and the sweeps still owed: one record, saved whole.
    public struct Tracking: Equatable, Codable, Sendable {
        public var hiding: [String: Hiding] = [:]
        public var sweeps: [String: Sweep] = [:]
        public init() {}

        /// Takes the list's look; true when anything changed. A chat hiding more is owed a sweep
        /// (a newer gain restarts one still owed). Chats missing from `now` keep their state.
        public mutating func follow(_ now: [String: Hiding], at date: Date) -> Bool {
            guard now.contains(where: { hiding[$0.key] != $0.value }) else { return false }
            for id in NotificationRows.hidingMore(before: hiding, now: now) {
                sweeps[id] = Sweep(hiding: now[id]!, gained: date)
            }
            hiding.merge(now) { $1 }
            return true
        }

        /// A sweep that ran: chats the snapshot holds now are confirmed as of its start; a chat
        /// confirmed and past its window when it started is done, unless it gained again since.
        public mutating func swept(_ ran: [String: Sweep], held: Set<String>, started: Date) {
            for (id, sweep) in ran where sweeps[id] == sweep {
                if sweep.confirmed == nil, held.contains(id) {
                    sweeps[id]?.confirmed = started
                } else if let confirmed = sweep.confirmed, confirmed.addingTimeInterval(FixedChoices.messagesHiddenSweepSeconds) < started {
                    sweeps[id] = nil
                }
            }
        }

        /// When to sweep again: soon while a sweep could not run or a snapshot is not seen yet,
        /// else just after the earliest window ends; nil when none is owed.
        public func nextSweep(after started: Date, ran: Bool) -> Date? {
            guard !sweeps.isEmpty else { return nil }
            if !ran || sweeps.values.contains(where: { $0.confirmed == nil }) {
                return started.addingTimeInterval(FixedChoices.messagesHiddenSweepRetrySeconds)
            }
            return sweeps.values.compactMap(\.confirmed).map { $0.addingTimeInterval(FixedChoices.messagesHiddenSweepSeconds + 1) }.min()
        }
    }

    /// The extension's view of a chat holds `hiding`: Hide Media as on, every mark among its
    /// hidden messages. A chat the snapshot leaves out holds it too: its pushes show nothing.
    public static func holds(_ chat: TrustSnapshot.Conversation?, _ hiding: Hiding) -> Bool {
        guard let chat else { return true }
        if hiding.media, !chat.hidesMedia { return false }
        let marks = Set(hiding.marks.compactMap(ID16.init(uuidString:)))
        return marks.isSubset(of: chat.hiddenMessages)
    }

    /// Rows of `thread` that show exactly `seq`.
    public static func showing(_ rows: [DeliveredRow], thread: String, seq: UInt64) -> [String] {
        rows.filter { $0.thread == thread && $0.seq == seq }.map(\.identifier)
    }
}

/// The push secret (protocol §4): 32 random bytes in the shared Keychain group, made at the first
/// registration and sent with the token (`PUT /v1/devices/me/push`). Sign Out deletes it.
public enum PushSecret {
    public static func ensure(in secrets: any SecretStore) throws -> Data {
        if let existing = try secrets.read(.pushSecret), existing.count == 32 { return existing }
        let made = Crypto.random32()
        try secrets.write(.pushSecret, made)
        return made
    }
}
