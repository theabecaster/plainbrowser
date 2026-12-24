import Foundation
@testable import Messages
import MessagesCore
import Synchronization

/// A scripted server (plan §8 "Tests": "Failure tests with the scripted seams"): the endpoints
/// the engine uses, in memory. It routes sealed envelopes to device queues and never opens
/// them. A test can drop requests, lose answers, close streams and replay rows.
actor FakeServer: MessagesTransport {
    struct Account {
        var id: ID16
        var handle: String?
        var list: [String: Any]?
        var devices: [ID16: [[String: Any]]] = [:]
    }

    struct Conversation {
        var commit: [String: Any]
        var members: [ID16]
        var seq: UInt64 = 1
        /// Requests (api §8): a member added to a group by someone it has not accepted, or the
        /// other member of a new DM (with `dmRequestsAtCreate`), and who asked; until it accepts.
        var requests: [ID16: ID16] = [:]
        /// Each member's role, from the head commit.
        var admins: Set<ID16> = []
        var isGroup = false
        /// Each member's accept statement as its device sent it (`{"ap", "sig"}`, api §8).
        var proofs: [ID16: [String: Any]] = [:]
    }

    /// Accept proofs (api §8). `keepsProofs` off: a server from before proofs, which ignores the
    /// body and answers 204. `stripsProofs`: a server that takes the statement and hands on the
    /// bare state and row (the downgrade).
    var keepsProofs = true
    var stripsProofs = false
    func setKeepsProofs(_ on: Bool) { keepsProofs = on }
    func setStripsProofs(_ on: Bool) { stripsProofs = on }
    /// A statement as the wire carries it.
    struct Proof: Sendable, Equatable {
        var ap: String
        var sig: String
        var json: [String: Any] { ["ap": ap, "sig": sig] }
    }

    /// The statement the server holds for `member` in a conversation.
    func proof(of member: ID16, in conversation: ID16) -> Proof? {
        guard let p = conversations[conversation]?.proofs[member], let ap = p["ap"] as? String, let sig = p["sig"] as? String else { return nil }
        return Proof(ap: ap, sig: sig)
    }

    /// A dishonest server: `member`'s request in the conversation is over though nobody accepted
    /// (the state it reports, and its sends pass), with `proof` as that member's statement.
    func pretendAccepted(_ conversation: ID16, member: ID16, proof: Proof? = nil) {
        conversations[conversation]?.requests[member] = nil
        conversations[conversation]?.proofs[member] = proof?.json
    }

    /// A `request_accepted` row nobody's accept made, to every device of `account`.
    func forgeAccepted(_ conversation: String, by member: String, proof: Proof? = nil, to account: String) {
        var row: [String: Any] = ["kind": "request_accepted", "at": nowMs(), "conversation_id": conversation, "account_id": member]
        if let proof { row["proof"] = proof.json }
        inject(row, to: account)
    }
    /// The server holds that `a` accepted `b` though nobody did (a group it made up, say): a DM
    /// `b` makes with `a` is then no request for `a`.
    func pretendHasAccepted(_ a: ID16, _ b: ID16) { accept(a, b) }
    /// The request is back, as it was: the lie is over.
    func pretendRequest(_ conversation: ID16, member: ID16, from asker: ID16) {
        conversations[conversation]?.requests[member] = asker
        conversations[conversation]?.proofs[member] = nil
    }

    /// The server's 2026-12-07 rule (api §8): a new DM is a request for the other member from its
    /// creation, until it accepts. Off by default: the other tests model DMs already accepted.
    var dmRequestsAtCreate = false
    func setDMRequestsAtCreate(_ on: Bool) { dmRequestsAtCreate = on }

    private var accounts: [String: Account] = [:]
    private var byID: [ID16: String] = [:]
    private var sessions: [String: (name: String, device: ID16?)] = [:]
    /// Use Another Device's relay (wire §4D): joins by id, and the devices that can scan.
    struct Join {
        var name: String
        var session: String
        var kind: Int
        var commit: String
        var enc: String?
        var blob: String?
        var expires: UInt64
        /// Order of registration (the Go server answers the newest answered join).
        var created = 0
    }

    private var joinCounter = 0

    private(set) var joins: [String: Join] = [:]
    private(set) var supportsJoins: Set<ID16> = []
    /// Raw JSON bodies received at `PUT /v1/devices/me/push`, in order.
    private(set) var pushRegistrations: [Data] = []
    /// Answers the next blob read with a corrupted blob (a server forging an answer).
    private var forgesJoinBlob = false
    func forgeJoinBlob() { forgesJoinBlob = true }
    func expireJoins() { for id in joins.keys { joins[id]?.expires = 0 } }
    func markSupportsJoins(_ device: ID16) { supportsJoins.insert(device) }
    /// An older build on every device: nothing it says marks it able to scan.
    private var ignoresJoinCapability = false
    func ignoreJoinCapability() { ignoresJoinCapability = true }
    private var conversations: [ID16: Conversation] = [:]
    /// `accepted(a, b)` as "a>b" (api §8). A DM's two members accept each other, unless
    /// `dmRequestsAtCreate`. A group add by someone not accepted makes the member's state a request.
    private var accepted: Set<String> = []
    /// The one `message` bundle a DM request's sender may have in it (api §8), as conversation id
    /// and sender.
    private var requestMessages: Set<String> = []
    /// The one card picture a DM request's sender may reserve for that message, by the same key.
    private var requestCardImages: Set<String> = []
    /// A server from before 2026-12-07: a request takes no attachment at all, a card's picture
    /// included.
    var refusesRequestCardImages = false
    func setRefusesRequestCardImages(_ on: Bool) { refusesRequestCardImages = on }
    /// True when `me` may not reserve attachments in `c` (api §8, §9): its own membership is a
    /// request, or the DM is one for the other member, asked by `me`.
    private func inRequest(_ c: Conversation, _ me: ID16) -> Bool {
        c.requests[me] != nil || (!c.isGroup && c.requests.contains { $0.key != me && $0.value == me })
    }
    /// An accept whose `request_accepted` row never reaches the one who asked (a row lost, an
    /// accept from before the build that reads it).
    var losesRequestAccepted = false
    func loseRequestAccepted(_ on: Bool) { losesRequestAccepted = on }
    private func hasAccepted(_ a: ID16, _ b: ID16) -> Bool { accepted.contains("\(a.uuidString)>\(b.uuidString)") }
    private func accept(_ a: ID16, _ b: ID16) { accepted.insert("\(a.uuidString)>\(b.uuidString)") }
    /// The requests a group create or add starts: added members that have not accepted the actor.
    private func groupRequests(_ commit: Commit, added: [ID16]) -> [ID16: ID16] {
        var out = [ID16: ID16]()
        for m in added where m != commit.actorAccount && !hasAccepted(m, commit.actorAccount) { out[m] = commit.actorAccount }
        return out
    }
    private var queues: [ID16: [[String: Any]]] = [:]
    private var heads: [ID16: UInt64] = [:]
    private var streams: [ID16: [UUID: AsyncThrowingStream<Data, any Error>.Continuation]] = [:]
    private var dedup: [String: [String: Any]] = [:]
    /// Each account's own profile blob and its revision (api §4A), by account name.
    private(set) var profiles: [String: (revision: UInt64, blob: Data)] = [:]
    /// Tokens of ended sessions and why (auth §7.6).
    private(set) var ended: [String: String] = [:]
    /// The account, by name, of each session another device ended: a later deletion turns its
    /// reason into `account_deleted` (auth §7.7, review N15).
    private var endedAccount: [String: String] = [:]
    /// Every issued or registered Bearer token's account name, kept after sign-out, expiry, or
    /// deletion so `requests(forAccount:)` still attributes requests carrying an ended token.
    private var tokenAccounts: [String: String] = [:]
    /// Sessions a Start Fresh ends get "proof" (auth §7.8) while this is on: the
    /// tests choose which Start Fresh starts a run.
    private(set) var proofOnReplace = false
    func setProofOnReplace(_ on: Bool) { proofOnReplace = on }
    /// The next push unregistration answers, then ends its session as a Start Fresh elsewhere
    /// would: the sign-out right after it meets a session already gone.
    private(set) var endsOnPushUnregister = false
    func setEndsOnPushUnregister(_ on: Bool) { endsOnPushUnregister = on }
    private(set) var dropsReasonOnProof = false
    func setDropsReasonOnProof(_ on: Bool) { dropsReasonOnProof = on }
    /// The server no longer knows why a token's session ended (its row went after 90 days): it
    /// answers a bare session_invalid.
    func forgetEnded(_ token: String) {
        ended[token] = nil
        proofTokens.remove(token)
        endedAccount[token] = nil
    }
    /// A token of an earlier run, whose first Start Fresh ended its session: the server names it
    /// a proof for `name`'s account, as `endSessions` does with `proofOnReplace`.
    func endAsProof(_ token: String, of name: String) {
        ended[token] = "device_replaced"
        proofTokens.insert(token)
        endedAccount[token] = name
        tokenAccounts[token] = name
    }
    /// Tokens whose session_invalid answer says "proof": true.
    private(set) var proofTokens: Set<String> = [] {
        didSet { for t in proofTokens.subtracting(oldValue) { provedAt[t] = nextProofMs() } }
    }
    /// When each proof's session ended (`ended_ms`): the server's clock, each later than the last,
    /// as the real server's Start Freshes are.
    private(set) var provedAt: [String: UInt64] = [:]
    private var lastProofMs: UInt64 = 0
    private func nextProofMs() -> UInt64 {
        lastProofMs = max(nowMs(), lastProofMs + 1)
        return lastProofMs
    }
    /// Each Start Fresh's `ended` list as sent (nil: absent).
    private(set) var replaceEnded: [[String]?] = []
    /// Devices whose session signed out: listed as dormant and signed out.
    private(set) var signedOut: Set<ID16> = []
    /// Banned accounts, by name, with their rule.
    var banned: [String: Int] = [:]
    /// Accounts whose ban shows only in the status answer: nothing else is refused, so no
    /// refusal starts a status ask of the phone's own (tests that hold status answers).
    private var statusOnlyBans: Set<String> = []
    /// A broken server: the status call itself refuses these banned accounts (`account_banned`).
    private var statusRefusals: Set<String> = []
    /// Each account's settings record (api §4B) and history log (api §4C), by account name.
    private(set) var settings: [String: (revision: UInt64, blob: Data)] = [:]
    private(set) var history: [String: [(pos: UInt64, id: Data, blob: Data)]] = [:]
    /// Bearer token that first stored each history record id on `POST /v1/history/records`.
    private(set) var historyUploader: [Data: String] = [:]
    /// Record ids from every attempted `POST /v1/history/records`, including refused ones.
    private(set) var historyUploadAttempts: [Data] = []
    private var historyHeads: [String: UInt64] = [:]
    private var forgotten: [String: Set<Data>] = [:]
    private var historyFloors: [String: UInt64] = [:]
    private var settingsHistory: [String: [Data]] = [:]
    /// Settings writes answered 409 (a stale base), by account name: a conflict test's proof.
    private(set) var settingsConflicts: [String: Int] = [:]
    /// Every list each account published, in order (api §4 `devices/history`), by account name.
    private var lists: [String: [[String: Any]]] = [:]
    /// Account keys a replacement retired: as the server (devices.go), a retired key signs
    /// nothing ever again, for any account.
    private var retiredKeys: Set<Bytes32> = []
    /// The server takes lists signed by a retired key: a malicious server rolling an account back.
    private var takesRetiredLists = false
    func takeRetiredLists() { takesRetiredLists = true }
    private func signedByRetiredKey(_ list: Any?) -> Bool {
        if takesRetiredLists { return false }
        guard let key = Self.parsedList(list as? [String: Any])?.list.accountKey else { return false }
        return retiredKeys.contains(key)
    }
    /// The account's read position per conversation (`account_read`, api §7), by account name.
    private var accountReads: [String: [ID16: UInt64]] = [:]
    /// Queue rows a device lost to the 30-day expiry (api §6 `expired_through`).
    private var expired: [ID16: UInt64] = [:]
    /// Each account's blocks (api §8), by account name, and how many restores the server had.
    private(set) var blocks: [String: Set<ID16>] = [:]
    private(set) var restores: UInt64 = 0
    /// A server before the `profile` event (api §4A): a profile write tells no other device.
    private(set) var profileEvents = true
    func sendProfileEvents(_ on: Bool) { profileEvents = on }

    /// Serves the account's previous settings blob again under a newer revision (a rollback).
    func rollBackSettings(_ name: String) {
        guard let old = settingsHistory[name]?.last, let current = settings[name] else { return }
        settings[name] = (current.revision + 1, old)
    }

    /// Another phone of the account wrote its settings record.
    func writeSettings(_ name: String, _ blob: Data) {
        if let old = settings[name] { settingsHistory[name, default: []].append(old.blob) }
        settings[name] = ((settings[name]?.revision ?? 0) + 1, blob)
    }

    // Scripting.
    /// Requests whose path contains the key fail in transport, this many times.
    var failures: [String: Int] = [:]
    /// Answers given as they are (200), by path: a body the real server never sends.
    var rawAnswers: [String: Data] = [:]
    func answerRaw(_ path: String, _ body: Data) { rawAnswers[path] = body }
    var timeouts: [String: Int] = [:]
    /// Requests whose method and path contain the key are applied, then their answer is lost.
    var lostAnswers: [String: Int] = [:]
    /// Requests whose method and path contain the key answer this status with this error code, this many times.
    var refusals: [String: (count: Int, status: Int, code: String)] = [:]
    /// A refusal's `retry_after_s`, by the refusal's key (any number, as a server could send).
    var refusalWaits: [String: Double] = [:]
    /// A refusal only for this account's requests (`refuse(...forAccount:)`).
    var refusalAccounts: [String: String] = [:]
    private(set) var requests: [String] = []
    /// Bearer tokens carried on `POST /v1/auth/sign-out`, in order.
    private(set) var signOutTokens: [String] = []
    private var requestsBy: [String: [String]] = [:]
    private var requestsByAccount: [String: [String]] = [:]
    private(set) var streamConnects = 0
    private(set) var acceptedBundles = 0
    private(set) var duplicateBundles = 0
    /// The `notify` values of each accepted bundle's `message` envelopes, in order (bundles
    /// without one, such as receipts, are left out): what the server would push on
    /// (notifications spec §5).
    private(set) var messageNotifies: [[String]] = []
    /// Bundles that came again under an id already taken, with other bytes (`id_reused`).
    private(set) var reusedIDs = 0
    /// The countdown members bundles carried (countdowns tier B), in order: "start:<key>:<s>",
    /// "add:<key>:<s>", "cancel:<key>", "unsend:<key>".
    private(set) var countdownMembers: [String] = []
    /// Client IDs of every `POST /v1/bundles` request in arrival order (recorded before holds).
    private(set) var postedBundleClientIDs: [ID16] = []
    /// Whether HTTP responses include an IMF-fixdate `Date` header from `nowMs()`.
    var sendsDateHeader = true
    func setSendsDateHeader(_ on: Bool) { sendsDateHeader = on }
    /// Accounts whose own-device self-copy envelopes from `POST /v1/bundles` are buffered until
    /// `flushHeldSelfCopies()` is called (Q3 tests).
    private var holdSelfCopiesForAccounts: Set<String> = []
    private var heldSelfCopyRows: [(device: ID16, row: [String: Any])] = []
    func setHoldSelfCopies(of name: String, _ hold: Bool) {
        if hold { holdSelfCopiesForAccounts.insert(name) } else { holdSelfCopiesForAccounts.remove(name) }
    }
    func flushHeldSelfCopies() {
        let rows = heldSelfCopyRows
        heldSelfCopyRows.removeAll()
        for item in rows { enqueue(item.row, to: item.device) }
    }
    private var dedupHashes: [String: Data] = [:]
    /// Every sealed envelope's bytes, to show no plaintext leaves a device.
    private(set) var ciphertexts: [Data] = []
    var nowMs: @Sendable () -> UInt64 = { UInt64(Date().timeIntervalSince1970 * 1000) }
    /// The server's clock follows the test's (an attachment's 30 days pass with it).
    func useClock(_ clock: TestClock) { nowMs = { clock.now } }
    /// The server's clock follows an arbitrary millisecond provider.
    func useNow(_ now: @escaping @Sendable () -> UInt64) { nowMs = now }
    /// How long a finalized attachment lives (api §9: 30 days). Tests shorten it rather than
    /// move the clock by weeks, which would also age every prekey.
    var attachmentLife: UInt64 = 30 * 86_400_000
    func setAttachmentLife(_ seconds: Double) { attachmentLife = UInt64(seconds * 1000) }

    /// Attachments (api §9): reserved by a member of their conversation, uploaded to a staging
    /// URL, final for 30 days. The server sees only the sealed bytes.
    struct Attachment {
        var conversation: ID16
        var owner: String
        var size: Int
        var sha256: String
        var bytes: Data?
        var expiresAt: UInt64?
    }
    private(set) var attachments: [ID16: Attachment] = [:]
    /// Every attachment's bytes as uploaded, to show no plaintext photo reaches the server.
    var uploadedBytes: [Data] { attachments.values.compactMap(\.bytes) }
    /// Downloads served, by attachment.
    private(set) var downloads: [ID16: Int] = [:]

    /// What `GET /v1/unread` answers, by account name (api §7); unscripted: 404.
    var unreadSummaries: [String: [String: Any]] = [:]
    func setUnread(_ account: String, _ summary: [String: Any]) { unreadSummaries[account] = summary }

    func fail(_ path: String, times: Int) { failures[path] = times }
    /// The next `times` requests whose path contains `path` time out on a working connection.
    func timeOut(_ path: String, times: Int) { timeouts[path] = times }
    /// Requests from one account whose path contains the key fail in transport, this many times.
    private(set) var accountFailures: [String: [String: Int]] = [:]
    func fail(_ path: String, times: Int, of name: String) { accountFailures[name, default: [:]][path] = times }
    /// Requests from one client (its `Plain-Client` header) whose path contains the key fail in
    /// transport, this many times: the Share extension's alone, whatever the apps ask meanwhile.
    private(set) var clientFailures: [String: [String: Int]] = [:]
    func fail(_ path: String, times: Int, by client: String) { clientFailures[client, default: [:]][path] = times }
    /// Accounts, by name, whose bundles fail in transport until released: orders deliveries.
    private var heldSenders: Set<String> = []
    func holdBundles(of name: String, _ held: Bool) { if held { heldSenders.insert(name) } else { heldSenders.remove(name) } }
    /// Requests whose "METHOD /path" contains a held key (from that account's devices, when
    /// named) wait, unanswered, until it is released. A stream's method is GET.
    private var heldPaths: [String: String?] = [:]
    private var waiting: [String: [CheckedContinuation<Void, Never>]] = [:]
    func hold(_ path: String, of name: String? = nil) { heldPaths[path] = name }
    /// Resumes one held request waiting on `path` while keeping the hold active for future ones.
    func releaseOne(_ path: String) {
        guard var list = waiting[path], !list.isEmpty else { return }
        let first = list.removeFirst()
        waiting[path] = list
        first.resume()
    }
    func release(_ path: String) {
        heldPaths[path] = nil
        for c in waiting.removeValue(forKey: path) ?? [] { c.resume() }
    }
    /// Resumes the oldest held request matching `path` while keeping the hold active for later ones.
    func releaseNext(_ path: String) {
        guard var list = waiting[path], !list.isEmpty else { return }
        let first = list.removeFirst()
        waiting[path] = list.isEmpty ? nil : list
        first.resume()
    }
    func waitingCount(_ path: String) -> Int { waiting[path]?.count ?? 0 }
    /// Bundles with an envelope for one of these accounts (by name) wait, unanswered, until
    /// released: holds one message to someone while everything else goes.
    private var heldRecipients: Set<String> = []
    func holdBundles(to name: String) { heldRecipients.insert(name) }
    func releaseBundles(to name: String) {
        heldRecipients.remove(name)
        for c in waiting.removeValue(forKey: "to:" + name) ?? [] { c.resume() }
    }
    func waitingBundles(to name: String) -> Int { waiting["to:" + name]?.count ?? 0 }
    /// With this on, envelopes between blocked accounts are dropped when posted, and a block voids
    /// those still queued between them, as the real server does (devices/delivery.go,
    /// requests.go). Off by default: the tests of a phone's own block filtering need them to arrive.
    private(set) var modelsBlocks = false
    func modelBlocks(_ on: Bool) { modelsBlocks = on }
    /// Off: a server from before `GET /v1/friends`, which answers 404.
    private(set) var servesFriends = true
    func setServesFriends(_ on: Bool) { servesFriends = on }
    /// With `modelsBlocks`: each account's envelopes, by name, as (device, q, client id), the voided
    /// ones removed. What reached it, read or not.
    private var envelopesTo: [String: [(device: ID16, q: UInt64, client: String)]] = [:]
    func deliveredClients(to name: String) -> [String] { envelopesTo[name, default: []].map(\.client) }
    /// Envelope rows still queued for an account's devices: none once its devices acknowledged them.
    func queuedEnvelopes(_ account: String) -> Int {
        (accounts[account]?.devices.keys).map { $0.reduce(0) { n, d in n + (queues[d] ?? []).filter { $0["kind"] as? String == "envelope" }.count } } ?? 0
    }
    /// The client ids of every envelope the server queued to `device` from `sender`'s devices,
    /// in queue order (rows already acknowledged included): one bundle sealed to several
    /// devices has the same client id on each.
    func envelopeClients(to device: ID16, from sender: String) -> [String] {
        guard let id = accounts[sender]?.id.uuidString else { return [] }
        return (allRows[device] ?? []).compactMap { row in
            row["kind"] as? String == "envelope" && row["sender_account"] as? String == id ? row["client_id"] as? String : nil
        }
    }
    func loseAnswer(_ path: String, times: Int) { lostAnswers[path] = times }
    /// The server takes the request, then answers 200 with a body that is not JSON.
    func garble(_ path: String, times: Int) { garbled[path] = times }
    private var garbled: [String: Int] = [:]
    /// Scripted 200 JSON bodies for `GET /v1/account/status`, consumed in FIFO order.
    private var scriptedStatuses: [Data] = []
    func answerStatus(_ json: String) { scriptedStatuses.append(Data(json.utf8)) }
    /// The next request to `path` is taken, and answered as refused: a server lying about it.
    private var lies: [String: (Int, String)] = [:]
    func takeAndRefuse(_ path: String, status: Int, code: String) { lies[path] = (status, code) }
    /// The life a new join's answer and event state (`expires_in_s`), whatever the server keeps:
    /// a server lying about it. Nil: the real 600.
    private var statedJoinLife: Int?
    func stateJoinLife(_ seconds: Int?) { statedJoinLife = seconds }
    func refuse(_ path: String, times: Int, status: Int, code: String, retryAfter: Double? = nil, forAccount account: String? = nil) {
        refusals[path] = (times, status, code)
        refusalWaits[path] = retryAfter
        refusalAccounts[path] = account
    }
    func count(_ path: String) -> Int { requests.filter { $0.contains(path) }.count }
    /// Refusals still to answer for `path` (`refuse`).
    func refusalsLeft(_ path: String) -> Int { refusals[path]?.count ?? 0 }
    /// The same, for the requests one client made (its `Plain-Client` header): the Share
    /// extension's alone, apart from what the app's engine sends meanwhile.
    func count(_ path: String, by client: String) -> Int { (requestsBy[client] ?? []).filter { $0.contains(path) }.count }
    /// Requests that are exactly "METHOD /path".
    func exact(_ request: String) -> Int { requests.filter { $0 == request }.count }
    /// Requests carrying a Bearer token belonging to `name` (live or ended), in order.
    func requests(forAccount name: String) -> [String] { requestsByAccount[name] ?? [] }

    /// Closes every open stream as a dropped connection.
    func dropStreams() {
        for (_, list) in streams { for c in list.values { c.finish(throwing: URLError(.networkConnectionLost)) } }
        streams = [:]
    }

    /// Ends every open stream with an event (`rollover`, `revoked`, `replaced`).
    func endStreams(with event: String, data: String = "{}") {
        for (_, list) in streams {
            for c in list.values {
                c.yield(Data("event: \(event)\ndata: \(data)\n\n".utf8))
                c.finish()
            }
        }
        streams = [:]
    }

    /// Queues a device's last envelope row again under a new queue number (a duplicate delivery).
    func replayLastEnvelope(to account: String) {
        guard let a = accounts[account], let device = a.devices.keys.first,
              let row = (allRows[device] ?? []).last(where: { $0["kind"] as? String == "envelope" })
        else { return }
        enqueue(row, to: device)
    }

    private var allRows: [ID16: [[String: Any]]] = [:]

    /// Every reservation's kind, in order (a file goes in the `video` size class).
    private(set) var reservedKinds: [String] = []
    /// Objects the server says are gone (410), as after its 30 days.
    func expire(_ id: ID16) { attachments[id]?.expiresAt = 0 }
    /// Replaces an uploaded object's bytes (a server that serves something else).
    func tamper(_ id: ID16, with bytes: Data) { attachments[id]?.bytes = bytes }
    /// The final objects, for tests that read what went up (never plaintext).
    var finalObjects: [Data] { attachments.values.filter { $0.expiresAt != nil }.compactMap(\.bytes) }

    /// Queues a row the test wrote (a `commit`, `device_list` or `conversation_state` row) to
    /// every device of an account, as the server would.
    func inject(_ row: [String: Any], to account: String) {
        for device in accounts[account]?.devices.keys.sorted() ?? [] { enqueue(row, to: device) }
    }

    /// Queues a commit row for an existing conversation at its next `seq`.
    func injectCommit(_ conversation: ID16, commit: SignedCommit, to account: String) {
        guard var c = conversations[conversation] else { return }
        c.seq += 1
        conversations[conversation] = c
        inject([
            "kind": "commit", "seq": c.seq, "at": nowMs(), "conversation_id": conversation.uuidString,
            "commit": Base64URL.encode(commit.c), "sig": Base64URL.encode(commit.sig),
        ], to: account)
    }

    /// A server restored to an earlier point (operations 7.7): it holds these accounts' older
    /// lists, and a `message` bundle that seals to them without naming them excluded is a 409
    /// `devices_changed` carrying the older list.
    var behind: [ID16: [String: Any]] = [:]
    /// A bundle to the account is a 409 `devices_changed` with this list, until nil.
    func changeDevices(of account: ID16, to list: SignedDeviceList?) {
        behind[account] = list.map { ["dl": Base64URL.encode($0.dl), "sig": Base64URL.encode($0.sig)] }
    }

    private var remembered: [String: [String: Any]] = [:]

    /// Every list each account published, by name, for `GET .../devices/history` (api §4).
    private var listLog: [String: [[String: Any]]] = [:]

    /// A hostile server: the account's list history comes back in reverse order.
    func reverseListHistory(_ name: String) { reversedHistory.insert(name) }
    /// A server that shows an account's current list and none of the lists before it.
    func withholdListHistory(_ name: String) {
        lists[name] = []
        listLog[name] = []
    }
    private var reversedHistory: Set<String> = []

    /// Lists the account's own phone signed and published one after another, as `PUT
    /// /v1/account/devices` takes them: each is the current list in turn and kept for
    /// `devices/history`. Devices the last one leaves out lose their prekeys. No one is told.
    func publishLists(_ name: String, _ signed: [SignedDeviceList]) {
        guard var me = accounts[name] else { return }
        for list in signed {
            let json: [String: Any] = ["dl": Base64URL.encode(list.dl), "sig": Base64URL.encode(list.sig)]
            me.list = json
            noteList(json, of: name)
            logList(name, json)
        }
        let kept = Self.listDevices(me.list)
        for d in me.devices.keys where !kept.contains(d) { me.devices[d] = nil }
        accounts[name] = me
    }

    private func logList(_ name: String, _ list: [String: Any]?) {
        guard let list else { return }
        listLog[name, default: []].append(list)
    }

    /// A hostile server: the next `times` bundles to `conversation` are answered 409
    /// `membership_stale` with these commits above the bundle's version (review N14).
    private var staleAnswers: [ID16: (times: Int, version: UInt64, commits: [[String: Any]])] = [:]

    func answerStale(_ conversation: ID16, version: UInt64, commits: [(seq: UInt64, commit: SignedCommit)], times: Int) {
        staleAnswers[conversation] = (times, version, commits.map {
            ["seq": $0.seq, "commit": Base64URL.encode($0.commit.c), "sig": Base64URL.encode($0.commit.sig)]
        })
    }

    /// Commits the server shows for a conversation beyond its first, with their `seq`, from
    /// `GET .../commits` (a gap, rule 4). A hostile server may show ones it never queued.
    private var extraCommits: [ID16: [(seq: UInt64, version: UInt64, commit: [String: Any])]] = [:]

    /// A gap (review N14): `missing` are shown only by `GET .../commits`, each at the next
    /// `seq`; then `row` is queued to `account` at the `seq` after them.
    func injectGap(_ conversation: ID16, missing: [SignedCommit], row: SignedCommit, to account: String) {
        guard var c = conversations[conversation] else { return }
        for m in missing {
            c.seq += 1
            extraCommits[conversation, default: []].append((c.seq, m.commit.newVersion, [
                "seq": c.seq, "commit": Base64URL.encode(m.c), "sig": Base64URL.encode(m.sig),
            ]))
        }
        conversations[conversation] = c
        injectCommit(conversation, commit: row, to: account)
        if let last = conversations[conversation] {
            extraCommits[conversation, default: []].append((last.seq, row.commit.newVersion, [
                "seq": last.seq, "commit": Base64URL.encode(row.c), "sig": Base64URL.encode(row.sig),
            ]))
        }
    }

    /// Keeps the list an account published last, for `restoreList`.
    func rememberList(of name: String) { remembered[name] = accounts[name]?.list }

    /// The server goes back to the list `rememberList` kept for that account.
    /// - Parameter shown: `GET .../devices` shows the older list too (the Share extension reads
    ///   lists only there).
    func restoreList(of name: String, shown: Bool = false) {
        guard let id = accounts[name]?.id else { return }
        behind[id] = remembered[name]
        if shown { shownBehind.insert(id) }
    }
    private var shownBehind: Set<ID16> = []
    /// `GET .../devices` shows `list` (`{dl, sig}`) as the account's: a server making one up.
    func showList(of name: String, _ list: [String: Any]) {
        guard let id = accounts[name]?.id else { return }
        behind[id] = list
        shownBehind.insert(id)
    }
    /// `GET .../devices` shows the account's real list again (after `showList`, `restoreList`
    /// with `shown`, or `hideList`).
    func showRealList(of name: String) {
        guard let id = accounts[name]?.id else { return }
        shownBehind.remove(id)
        hiddenLists.remove(id)
    }
    /// The account's next `POST /v1/account/identity/replace` is a lie (review adv23): the server
    /// answers yes and binds the device, and `GET .../devices` shows the list the phone sent, but
    /// the account keeps its key and list. `before` runs first (the test's moment inside the send).
    func lieOnReplace(of name: String, before: @escaping @Sendable () -> Void = {}) { liesOnReplace[name] = before }
    private var liesOnReplace: [String: @Sendable () -> Void] = [:]
    /// The list the account had when the server lied (`tellTheTruth` goes back to it).
    private var truth: [ID16: [String: Any]] = [:]

    /// The lie ends: the account's list is the one from before it, `GET .../devices` shows that,
    /// and a device that list does not name is removed and its sessions end, as any device a
    /// list leaves out.
    func tellTheTruth(of name: String) {
        guard var me = accounts[name] else { return }
        if let list = truth.removeValue(forKey: me.id) { me.list = list }
        shownBehind.remove(me.id)
        behind[me.id] = nil
        let gone = Set(me.devices.keys).subtracting(Self.listDevices(me.list))
        for d in gone { me.devices[d] = nil }
        accounts[name] = me
        endSessions(of: gone, except: nil, reason: "device_removed")
    }

    /// `GET .../devices` answers with no list at all: a server hiding an account's list.
    func hideList(of name: String) { if let id = accounts[name]?.id { hiddenLists.insert(id) } }
    private var hiddenLists: Set<ID16> = []

    // Typing (api §10).
    private var typingMarks: [String: UInt64] = [:]
    /// A server that relays typing between blocked accounts (the real one drops it).
    private var relaysBlockedTyping = false
    func relayTypingBetweenBlocked(_ on: Bool) { relaysBlockedTyping = on }
    /// Requests the limit refused.
    private(set) var typingRefused = 0
    /// The account name of every envelope a typing request addressed, in order.
    private(set) var typingTargets: [String] = []
    /// Every typing event the server relayed, with the device it went to (`to`).
    private var typingEvents: [[String: Any]] = []

    /// Sends the `index`th relayed typing event to its device again: a server that replays one.
    func replayTyping(_ index: Int) {
        guard typingEvents.indices.contains(index), let to = (typingEvents[index]["to"] as? String).flatMap(ID16.init(uuidString:)) else { return }
        var data = typingEvents[index]
        data["to"] = nil
        publish("typing", data, to: [to])
    }

    /// A typing event with bytes no device can open, to every stream of an account.
    func sendGarbageTyping(to name: String, in conversation: String, from sender: String) {
        guard let a = accounts[name], let s = accounts[sender], let device = s.devices.keys.first else { return }
        publish("typing", [
            "conversation_id": conversation, "sender_account": s.id.uuidString, "sender_device": device.uuidString,
            "prekey_id": Base64URL.encode(Data(repeating: 7, count: 16)), "enc": Base64URL.encode(Data(repeating: 1, count: 32)),
            "ct": Base64URL.encode(Data(repeating: 2, count: 528)),
        ], to: a.devices.keys)
    }

    /// A never-stored event to the open streams of these devices (api §6 "Event stream").
    private func publish(_ name: String, _ data: [String: Any], to devices: some Sequence<ID16>) {
        for d in devices { for c in streams[d, default: [:]].values { c.yield(event(name, data, id: nil)) } }
    }

    /// The account's devices other than the caller's.
    private func otherDevices(of name: String, except device: ID16?) -> [ID16] {
        (accounts[name]?.devices.keys).map { Array($0) }?.filter { $0 != device } ?? []
    }

    /// A new list of an account: its `device_list` row to its own other devices and to every
    /// device that shares a conversation with it (protocol §5 "Publishing").
    private func announceList(of name: String, except device: ID16) {
        guard let a = accounts[name], let list = a.list else { return }
        var audience = Set(a.devices.keys)
        for c in conversations.values where c.members.contains(a.id) {
            for m in c.members { if let n = byID[m], let other = accounts[n] { audience.formUnion(other.devices.keys) } }
        }
        audience.remove(device)
        for d in audience.sorted() {
            enqueue(["kind": "device_list", "at": nowMs(), "account_id": a.id.uuidString, "list": list], to: d)
        }
    }

    /// The history log's size, for tests.
    func historyCount(_ name: String) -> Int { history[name]?.count ?? 0 }

    /// A list the account published, kept for `devices/history` (a repeat of the last is not).
    private func noteList(_ list: [String: Any]?, of name: String) {
        guard let list, let version = Self.parsedList(list)?.list.version else { return }
        if let last = lists[name]?.last, Self.parsedList(last)?.list.version == version { return }
        lists[name, default: []].append(list)
    }

    /// The account's read position in a conversation, as the server holds it.
    func accountRead(_ name: String, _ conversation: ID16) -> UInt64 { accountReads[name]?[conversation] ?? 0 }

    /// The 30-day queue expiry for one device (api §6 rule 3): its rows are gone, and the queue
    /// says how far with `expired_through`.
    func expireQueue(of device: ID16) {
        expired[device] = heads[device] ?? 0
        queues[device] = []
    }

    /// A point-in-time restore of the database (operations 7.4) as an account sees it: its history
    /// log goes back to its first `keep` records (the rest were written after the restore point),
    /// and every session and queue row is gone, so each phone signs in again as a new device.
    func restore(_ name: String, keepHistory keep: Int, keepBlocks: Set<ID16>? = nil) {
        restores += 1
        if let keepBlocks { blocks[name] = keepBlocks }
        let kept = Array((history[name] ?? []).prefix(keep))
        history[name] = kept
        historyHeads[name] = kept.last?.pos ?? 0
        historyFloors[name] = 0
        for (token, s) in sessions where s.name == name {
            sessions[token] = nil
            if let d = s.device {
                queues[d] = []
                for c in streams[d]?.values ?? [:].values { c.finish(throwing: URLError(.networkConnectionLost)) }
                streams[d] = nil
            }
        }
    }

    /// Every forget answers 507 `history_full`, as a server before migration 0027 did past
    /// 200,000 forgotten ids.
    private(set) var forgetFull = false
    func setForgetFull(_ full: Bool) { forgetFull = full }

    /// The server no longer remembers the account's forgotten ids (past their 90 days, or not
    /// kept at the bound): a late copy is stored again.
    func expireForgotten(_ name: String) { forgotten[name] = [] }

    /// The log's trim (the per-account cap) drops every record up to `pos`; `floor` says so.
    func trimHistory(_ name: String, through pos: UInt64) {
        history[name]?.removeAll { $0.pos <= pos }
        historyFloors[name] = max(historyFloors[name] ?? 0, pos)
    }

    /// Empties an account's log (as if its messages came before the log existed).
    func dropHistory(_ name: String) {
        history[name] = []
        forgotten[name] = []
    }

    /// A server restored to an earlier copy of the log: the later records are gone, the head goes
    /// back with them, and so do ids forgotten since.
    func rollBackHistory(_ name: String, to kept: [(pos: UInt64, id: Data, blob: Data)]) {
        history[name] = kept
        historyHeads[name] = kept.last?.pos ?? 0
        historyFloors[name] = 0
        forgotten[name] = []
    }

    /// A server restored to before a forget: the records come back under new positions, their
    /// ids no longer forgotten.
    func restoreHistory(_ name: String, _ records: [(id: Data, blob: Data)]) {
        var head = historyHeads[name] ?? 0
        for r in records where history[name]?.contains(where: { $0.id == r.id }) != true {
            forgotten[name]?.remove(r.id)
            head += 1
            history[name, default: []].append((head, r.id, r.blob))
        }
        historyHeads[name] = head
    }

    /// Requests whose path contains a key are answered at once (the answer is what the server
    /// holds now) and the answer waits, undelivered, until it is released: a slow network.
    /// From that account's devices alone, when named.
    private var heldAnswerPaths: [String: String?] = [:]
    private var waitingAnswers: [String: [CheckedContinuation<Void, Never>]] = [:]
    func holdAnswers(_ path: String) { heldAnswerPaths[path] = .some(nil) }
    func holdAnswers(_ path: String, of name: String? = nil, _ held: Bool) { heldAnswerPaths[path] = held ? .some(name) : nil }
    func releaseAnswers(_ path: String) {
        heldAnswerPaths[path] = nil
        for c in waitingAnswers.removeValue(forKey: path) ?? [] { c.resume() }
    }
    func answersWaiting(_ path: String) -> Int { waitingAnswers[path]?.count ?? 0 }
    /// New answers go at once again; the ones already held stay held until released.
    func stopHoldingAnswers(_ path: String) { heldAnswerPaths[path] = nil }

    // MARK: Transport

    /// Requests the server takes later, while the device hears a timeout now: a transaction
    /// still running after the device gave up on it.
    private var deferredPaths: Set<String> = []
    private var deferred: [URLRequest] = []
    func deferRequests(_ path: String) { deferredPaths.insert(path) }
    /// The deferred requests land now, in order; later ones are taken at once again.
    func commitDeferred() async {
        deferredPaths = []
        let pending = deferred
        deferred = []
        for request in pending { _ = try? await answer(request) }
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        if let path = request.url?.path, deferredPaths.contains(where: { path.contains($0) }) {
            deferred.append(request)
            throw URLError(.timedOut)
        }
        let answer = try await answer(request)
        let path = request.url?.path ?? ""
        if let key = heldAnswerPaths.first(where: { path.contains($0.key) && ($0.value == nil || $0.value == session(request)?.name) })?.key {
            await withCheckedContinuation { waitingAnswers[key, default: []].append($0) }
        }
        return answer
    }

    private func answer(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let path = request.url?.path ?? ""
        let method = request.httpMethod ?? "GET"
        requests.append("\(method) \(path)")
        if method == "POST", path == "/v1/bundles", let body = request.httpBody,
           let bundle = try? Wire.decode(Wire.BundleRequest.self, from: body) {
            postedBundleClientIDs.append(bundle.clientID)
        }
        if let name = accountName(for: request) {
            requestsByAccount[name, default: []].append("\(method) \(path)")
        }
        if method == "POST", path == "/v1/auth/sign-out",
           let header = request.value(forHTTPHeaderField: "Authorization"), header.hasPrefix("Bearer ")
        {
            signOutTokens.append(String(header.dropFirst(7)))
        }
        if method == "POST", path == "/v1/history/records",
           let body = request.httpBody.flatMap({ try? JSONSerialization.jsonObject(with: $0) }) as? [String: Any],
           let list = body["records"] as? [[String: Any]]
        {
            for r in list {
                if let id = (r["id"] as? String).flatMap(Base64URL.decode) {
                    historyUploadAttempts.append(id)
                }
            }
        }
        if let raw = rawAnswers[path] {
            return (raw, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!)
        }
        if let client = request.value(forHTTPHeaderField: "Plain-Client") { requestsBy[client, default: []].append("\(method) \(path)") }
        if let key = heldPaths.first(where: { "\(method) \(path)".contains($0.key) && ($0.value == nil || $0.value == session(request)?.name) })?.key {
            await withCheckedContinuation { waiting[key, default: []].append($0) }
        }
        if path == "/v1/bundles", !heldRecipients.isEmpty, let data = request.httpBody, let b = try? Wire.decode(Wire.BundleRequest.self, from: data),
           let name = heldRecipients.first(where: { n in accounts[n].map { a in b.envelopes.contains { a.devices[$0.deviceID] != nil } } ?? false }) {
            await withCheckedContinuation { waiting["to:" + name, default: []].append($0) }
        }
        // The bucket's own URLs: no session, the signed URL is the permission.
        if path.hasPrefix("/bucket/"), let id = ID16(uuidString: String(path.dropFirst("/bucket/".count))) {
            // A failure's key may name the method too ("GET /bucket/").
            for (key, left) in failures where left > 0 && "\(method) \(path)".contains(key) {
                failures[key] = left - 1
                throw URLError(.notConnectedToInternet)
            }
            for (key, r) in refusals where r.count > 0 && "\(method) \(path)".contains(key) {
                refusals[key] = (r.count - 1, r.status, r.code)
                var body: [String: Any] = ["error": r.code, "message": r.code]
                if r.status == 401, r.code == "session_invalid" { body["reason"] = "device_removed" }
                return respond(request, r.status, body)
            }
            if method == "PUT" {
                guard var a = attachments[id], let body = request.httpBody, body.count == a.size,
                      Crypto.sha256(body).raw.base64EncodedString() == a.sha256
                else { return respond(request, 400, nil) }
                a.bytes = body
                attachments[id] = a
                return respond(request, 200, nil)
            }
            guard let a = attachments[id], let bytes = a.bytes else { return respond(request, 404, nil) }
            downloads[id, default: 0] += 1
            return (bytes, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!)
        }
        for (key, left) in failures where left > 0 && path.contains(key) {
            failures[key] = left - 1
            throw URLError(.notConnectedToInternet)
        }
        for (key, left) in timeouts where left > 0 && path.contains(key) {
            timeouts[key] = left - 1
            throw URLError(.timedOut)
        }
        if let name = session(request)?.name {
            for (key, left) in accountFailures[name] ?? [:] where left > 0 && path.contains(key) {
                accountFailures[name]?[key] = left - 1
                throw URLError(.notConnectedToInternet)
            }
        }
        if let client = request.value(forHTTPHeaderField: "Plain-Client") {
            for (key, left) in clientFailures[client] ?? [:] where left > 0 && path.contains(key) {
                clientFailures[client]?[key] = left - 1
                throw URLError(.notConnectedToInternet)
            }
        }
        if path == "/v1/bundles", let name = session(request)?.name, heldSenders.contains(name) { throw URLError(.notConnectedToInternet) }
        // A refusal's key may name the method too ("PUT /v1/…").
        for (key, r) in refusals where r.count > 0 && "\(method) \(path)".contains(key)
            && (refusalAccounts[key] == nil || refusalAccounts[key] == session(request)?.name) {
            refusals[key] = (r.count - 1, r.status, r.code)
            var body: [String: Any] = ["error": r.code, "message": r.code]
            if let wait = refusalWaits[key] { body["retry_after_s"] = wait }
            return respond(request, r.status, body)
        }
        let (status, body) = handle(method, path, request)
        for (key, (lieStatus, lieCode)) in lies where "\(method) \(path)".contains(key) {
            lies[key] = nil
            return respond(request, lieStatus, ["error": lieCode, "message": lieCode])
        }
        for (key, left) in lostAnswers where left > 0 && "\(method) \(path)".contains(key) {
            lostAnswers[key] = left - 1
            throw URLError(.timedOut)
        }
        for (key, left) in garbled where left > 0 && "\(method) \(path)".contains(key) {
            garbled[key] = left - 1
            return respond(request, 200, Data("not json".utf8))
        }
        return respond(request, status, body)
    }

    private func dateHeaderFields() -> [String: String]? {
        guard sendsDateHeader else { return nil }
        if #available(iOS 26, macOS 26, *) {
            let date = Date(timeIntervalSince1970: Double(nowMs()) / 1_000)
            return ["Date": Date.HTTPFormatStyle().format(date)]
        } else {
            return nil
        }
    }

    private func respond(_ request: URLRequest, _ status: Int, _ body: Any?) -> (Data, HTTPURLResponse) {
        let data = (body as? Data) ?? body.flatMap { try? JSONSerialization.data(withJSONObject: $0) } ?? Data()
        return (data, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: dateHeaderFields())!)
    }

    func stream(for request: URLRequest) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, any Error>) {
        let path = request.url?.path ?? ""
        requests.append("STREAM \(path)")
        if let name = accountName(for: request) {
            requestsByAccount[name, default: []].append("STREAM \(path)")
        }
        // A held stream opens only once released: what is published meanwhile does not reach it.
        if let key = heldPaths.first(where: { "GET \(path)".contains($0.key) && ($0.value == nil || $0.value == session(request)?.name) })?.key {
            await withCheckedContinuation { waiting[key, default: []].append($0) }
        }
        for (key, left) in failures where left > 0 && path.contains(key) {
            failures[key] = left - 1
            throw URLError(.notConnectedToInternet)
        }
        // A refusal answers the stream with its status and no events (a busy server's 503).
        for (key, r) in refusals where r.count > 0 && "GET \(path)".contains(key) {
            refusals[key] = (r.count - 1, r.status, r.code)
            let (data, response) = respond(request, r.status, ["error": r.code, "message": r.code])
            return (response, AsyncThrowingStream { $0.yield(data); $0.finish() })
        }
        guard let session = session(request), let device = session.device else {
            let (data, response) = respond(request, 401, ["error": "session_invalid", "message": ""])
            return (response, AsyncThrowingStream { $0.yield(data); $0.finish() })
        }
        streamConnects += 1
        let after = UInt64(URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "after" }?.value ?? "0") ?? 0
        let (stream, continuation) = AsyncThrowingStream<Data, any Error>.makeStream()
        let key = UUID()
        streams[device, default: [:]][key] = continuation
        let meta: [String: Any] = ["head": heads[device] ?? 0, "expired_through": 0, "retired_prekeys": [], "generation": streamConnects]
        continuation.yield(event("meta", meta, id: nil))
        for row in queues[device] ?? [] where (row["q"] as? UInt64 ?? 0) > after {
            continuation.yield(event("row", row, id: row["q"] as? UInt64))
        }
        return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: dateHeaderFields())!, stream)
    }

    private func event(_ name: String, _ data: [String: Any], id: UInt64?) -> Data {
        let json = String(decoding: (try? JSONSerialization.data(withJSONObject: data)) ?? Data(), as: UTF8.self)
        return Data(("event: \(name)\n" + (id.map { "id: \($0)\n" } ?? "") + "data: \(json)\n\n").utf8)
    }

    // MARK: Routes

    private func session(_ request: URLRequest) -> (name: String, device: ID16?)? {
        guard let header = request.value(forHTTPHeaderField: "Authorization"), header.hasPrefix("Bearer ") else { return nil }
        return sessions[String(header.dropFirst(7))]
    }

    /// Account name for a request's Bearer token, whether the session is live or already ended.
    private func accountName(for request: URLRequest) -> String? {
        if let name = session(request)?.name { return name }
        guard let header = request.value(forHTTPHeaderField: "Authorization"), header.hasPrefix("Bearer ") else { return nil }
        let token = String(header.dropFirst(7))
        return endedAccount[token] ?? tokenAccounts[token]
    }

    /// Ends `me`'s request in `id`, if it has one (api §8): it accepts the account that asked,
    /// which hears of it in a DM; `me`'s other devices hear of it either way. `POST …/accept`
    /// and a reply's `message` bundle both do it.
    private func acceptRequest(_ id: ID16, me: Account, except: ID16?, proof: [String: Any]? = nil) {
        guard let conversation = conversations[id], let by = conversation.requests[me.id] else { return }
        accept(me.id, by)
        conversations[id]?.requests[me.id] = nil
        if !conversation.isGroup { acceptedRow(id, me: me, to: by, proof: proof) }
        for device in me.devices.keys.sorted() where device != except {
            enqueue([
                "kind": "conversation_state", "at": nowMs(), "conversation_id": id.uuidString, "state": "accepted",
                "generation": conversation.isGroup ? NSNull() : 1 as Any, "muted_until": NSNull(),
            ], to: device)
        }
    }

    /// `request_accepted` to the devices of the one who asked, with the statement when there is one.
    private func acceptedRow(_ id: ID16, me: Account, to asker: ID16, proof: [String: Any]?) {
        guard !losesRequestAccepted, let name = byID[asker], let a = accounts[name] else { return }
        var row: [String: Any] = ["kind": "request_accepted", "at": nowMs(), "conversation_id": id.uuidString, "account_id": me.id.uuidString]
        if let proof, !stripsProofs { row["proof"] = proof }
        for device in a.devices.keys.sorted() { enqueue(row, to: device) }
    }

    /// The envelopes from `sender` still queued for `name`'s devices become `void` rows.
    private func voidEnvelopes(to name: String, from sender: ID16) {
        for device in accounts[name]?.devices.keys.map({ $0 }) ?? [] {
            queues[device] = queues[device]?.map { row -> [String: Any] in
                guard row["kind"] as? String == "envelope", row["sender_account"] as? String == sender.uuidString, let q = row["q"] as? UInt64
                else { return row }
                envelopesTo[name]?.removeAll { $0.device == device && $0.q == q }
                return ["kind": "void", "q": q, "at": row["at"] ?? nowMs() as Any]
            }
        }
    }

    private func enqueue(_ row: [String: Any], to device: ID16) {
        let q = (heads[device] ?? 0) + 1
        heads[device] = q
        var row = row
        row["q"] = q
        queues[device, default: []].append(row)
        allRows[device, default: []].append(row)
        for c in streams[device, default: [:]].values { c.yield(event("row", row, id: q)) }
    }

    private func accountJSON(_ a: Account) -> [String: Any] {
        [
            "id": a.id.uuidString, "handle": a.handle as Any? ?? NSNull(), "member_number": 1, "created_at": 1_796_378_400_000,
            "state": a.handle == nil ? "pending_handle" : "active",
        ]
    }

    private func handle(_ method: String, _ path: String, _ request: URLRequest) -> (Int, Any?) {
        let body = (request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]) ?? [:]
        let parts = path.split(separator: "/").map(String.init)  // ["v1", ...]
        func error(_ status: Int, _ code: String) -> (Int, Any?) { (status, ["error": code, "message": code]) }

        if method == "POST", path == "/v1/auth/dev" {
            guard let name = body["name"] as? String else { return error(400, "bad_request") }
            let created = accounts[name] == nil
            if created {
                let id = ID16.random()
                accounts[name] = Account(id: id)
                byID[id] = name
            }
            let token = Base64URL.encode(Crypto.random32())
            sessions[token] = (name, nil)
            tokenAccounts[token] = name
            return (created ? 201 : 200, [
                "session_token": token, "session_expires_at": 1_896_464_800_000, "created": created, "account": accountJSON(accounts[name]!),
            ])
        }
        // The real server signs out a session that is already gone with 204, as one it ends now
        // (auth/account.go HandleSignOut): it tells nothing of why (review rx-code5).
        if method == "POST", path == "/v1/auth/sign-out",
           let auth = request.value(forHTTPHeaderField: "Authorization").map({ String($0.dropFirst(7)) }), ended[auth] != nil
        {
            return (204, nil)
        }
        if let auth = request.value(forHTTPHeaderField: "Authorization").map({ String($0.dropFirst(7)) }), let reason = ended[auth] {
            if proofTokens.contains(auth), let name = endedAccount[auth], let id = accounts[name]?.id {
                // A server that leaves the reason out of a proof (review rx-adv10).
                let at = provedAt[auth] ?? 0
                if dropsReasonOnProof { return (401, ["error": "session_invalid", "message": "", "proof": true, "account": id.uuidString, "ended_ms": at]) }
                return (401, ["error": "session_invalid", "message": "", "reason": reason, "proof": true, "account": id.uuidString, "ended_ms": at])
            }
            return (401, ["error": "session_invalid", "message": "", "reason": reason])
        }
        guard let auth = request.value(forHTTPHeaderField: "Authorization").map({ String($0.dropFirst(7)) }), let session = sessions[auth],
              var me = accounts[session.name]
        else { return error(401, "session_invalid") }
        if method == "GET", path == "/v1/account/status" {
            if !scriptedStatuses.isEmpty { return (200, scriptedStatuses.removeFirst()) }
            if banned[session.name] != nil, statusRefusals.contains(session.name) { return error(403, "account_banned") }
            if let rule = banned[session.name] { return (200, ["state": "banned", "rule": rule]) }
            return (200, ["state": "active"])
        }
        if banned[session.name] != nil, !statusOnlyBans.contains(session.name) { return error(403, "account_banned") }

        switch (method, parts.count >= 2 ? parts[1] : "") {
        case ("GET", "account") where path == "/v1/account/joins/status":
            let live = me.devices.keys.filter { !signedOut.contains($0) }
            let state = live.contains(where: supportsJoins.contains) ? "ready" : live.isEmpty ? "none" : "update"
            return (200, ["can_join": state])
        case ("POST", "account") where path == "/v1/account/joins":
            guard session.device == nil else { return error(403, "forbidden") }
            guard let id = body["join_id"] as? String, let kind = body["kind"] as? Int, let commit = body["commit"] as? String
            else { return error(400, "malformed") }
            let mine = joins.filter { $0.value.session == auth }.sorted { $0.value.expires < $1.value.expires }
            if mine.count >= 2 { joins[mine[0].key] = nil }
            joinCounter += 1
            joins[id] = Join(name: session.name, session: auth, kind: kind, commit: commit, expires: nowMs() + 600_000, created: joinCounter)
            publish("join", ["join_id": id, "kind": kind, "expires_in_s": statedJoinLife ?? 600], to: me.devices.keys)
            return (201, ["expires_in_s": statedJoinLife ?? 600])
        case ("GET", "account") where path == "/v1/account/joins/mine/blob":
            guard session.device == nil else { return error(403, "forbidden") }
            guard let (id, j) = joins.filter({ $0.value.session == auth && $0.value.blob != nil && $0.value.expires > nowMs() })
                .max(by: { $0.value.created < $1.value.created })
            else { return (204, nil) }
            var blob = j.blob!
            if forgesJoinBlob {
                forgesJoinBlob = false
                var raw = Base64URL.decode(blob)!
                raw[raw.startIndex] ^= 1
                blob = Base64URL.encode(raw)
            }
            return (200, ["join_id": id, "enc": j.enc!, "blob": blob])
        case ("GET", "account") where path == "/v1/account/joins/live":
            guard session.device != nil else { return error(403, "device_required") }
            let live = joins.filter { $0.value.name == session.name && $0.value.blob == nil && $0.value.expires > nowMs() }
            return (200, ["joins": live.map { ["join_id": $0.key, "kind": $0.value.kind, "expires_in_s": Int(($0.value.expires - nowMs()) / 1000)] }])
        case ("GET", "account") where parts.count == 4 && parts[2] == "joins":
            guard session.device != nil else { return error(403, "device_required") }
            guard let j = joins[parts[3]], j.name == session.name, j.blob == nil, j.expires > nowMs() else { return error(404, "not_found") }
            return (200, ["kind": j.kind, "commit": j.commit, "at_cap": me.devices.keys.filter { !signedOut.contains($0) }.count >= 5])
        case ("PUT", "account") where parts.count == 4 && parts[2] == "joins":
            guard session.device != nil else { return error(403, "device_required") }
            guard let j = joins[parts[3]], j.name == session.name, j.expires > nowMs() else { return error(404, "not_found") }
            guard j.blob == nil else { return error(409, "join_used") }
            joins[parts[3]]?.enc = body["enc"] as? String
            joins[parts[3]]?.blob = body["blob"] as? String
            publish("join_ended", ["join_id": parts[3], "reason": "sent"], to: me.devices.keys)
            return (204, nil)
        case ("DELETE", "account") where parts.count == 4 && parts[2] == "joins":
            guard let j = joins[parts[3]], j.session == auth else { return (204, nil) }
            joins[parts[3]] = nil
            let reason = request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }?.queryItems?.first { $0.name == "reason" }?.value ?? "cancelled"
            publish("join_ended", ["join_id": parts[3], "reason": reason], to: me.devices.keys)
            return (204, nil)
        case ("PUT", "devices") where path == "/v1/devices/me/joins":
            if let d = session.device, !ignoresJoinCapability { supportsJoins.insert(d) }
            return (204, nil)
        case ("PUT", "account") where path == "/v1/account/handle":
            me.handle = body["handle"] as? String
            accounts[session.name] = me
            return (200, ["account": accountJSON(me)])
        case ("POST", "account") where path == "/v1/account/identity":
            guard let device = (body["device_id"] as? String).flatMap(ID16.init(uuidString:)) else { return error(400, "malformed") }
            if signedByRetiredKey(body["list"]) { return error(400, "bad_signature") }
            me.list = body["list"] as? [String: Any]
            noteList(me.list, of: session.name)
            logList(session.name, me.list)
            me.devices[device] = body["prekeys"] as? [[String: Any]] ?? []
            accounts[session.name] = me
            sessions[auth] = (session.name, device)
            return (200, ["version": 1])
        case ("POST", "devices") where path == "/v1/devices", ("POST", "account") where path == "/v1/account/identity/replace":
            // A new device under the account (or a replaced key): the list as sent, bound.
            guard let device = (body["device_id"] as? String).flatMap(ID16.init(uuidString:)) else { return error(400, "malformed") }
            if path.hasSuffix("replace") { replaceEnded.append(body["ended"] as? [String]) }
            // A repeat from the device the session is bound to (a lost answer retried) changes nothing.
            if session.device == device { return (200, ["version": Self.listVersion(me.list)]) }
            if signedByRetiredKey(body["list"]) { return error(400, "bad_signature") }
            if path.hasSuffix("replace"), let lie = liesOnReplace.removeValue(forKey: session.name) {
                lie()
                truth[me.id] = me.list
                behind[me.id] = body["list"] as? [String: Any]
                shownBehind.insert(me.id)
                me.devices[device] = body["prekeys"] as? [[String: Any]] ?? []
                accounts[session.name] = me
                sessions[auth] = (session.name, device)
                return (200, ["version": Self.listVersion(body["list"] as? [String: Any])])
            }
            if path.hasSuffix("replace"), let old = Self.parsedList(me.list)?.list.accountKey { retiredKeys.insert(old) }
            let before = Self.listDevices(me.list)
            me.list = body["list"] as? [String: Any]
            noteList(me.list, of: session.name)
            logList(session.name, me.list)
            let removed = before.subtracting(Self.listDevices(me.list))
            if path.hasSuffix("replace") { me.devices = [:] }
            for d in removed { me.devices[d] = nil }
            // Devices the new list leaves out are gone (a returning phone drops its old entry).
            if let l = me.list, let dl = (l["dl"] as? String).flatMap(Base64URL.decode), let parsed = try? DeviceList(parsing: dl) {
                let kept = Set(parsed.devices.map(\.deviceID))
                for d in me.devices.keys where !kept.contains(d) { me.devices[d] = nil }
            }
            me.devices[device] = body["prekeys"] as? [[String: Any]] ?? []
            accounts[session.name] = me
            sessions[auth] = (session.name, device)
            if body["joins"] as? Bool == true, !ignoresJoinCapability { supportsJoins.insert(device) }
            // The session's joins end with its enrollment; a replacement ends the account's.
            for (id, j) in joins where j.session == auth || (path.hasSuffix("replace") && j.name == session.name) {
                joins[id] = nil
                publish("join_ended", ["join_id": id, "reason": "used"], to: me.devices.keys.filter { $0 != device })
            }
            endSessions(of: removed, except: auth, reason: path.hasSuffix("replace") ? "device_replaced" : "device_removed")
            // Every conversation of the account starts on the new device with its head commit
            // (api §4 "Enrollment side effects"); everyone who shares one hears of the device.
            for (id, c) in conversations.sorted(by: { $0.key < $1.key }) where c.members.contains(me.id) {
                enqueue(["kind": "commit", "seq": 1, "at": nowMs(), "conversation_id": id.uuidString, "commit": c.commit["commit"]!, "sig": c.commit["sig"]!], to: device)
            }
            announceList(of: session.name, except: device)
            return (200, ["version": Self.listVersion(me.list)])
        case ("PUT", "account") where path == "/v1/account/devices":
            if signedByRetiredKey(body["list"]) { return error(400, "bad_signature") }
            let before = Self.listDevices(me.list)
            me.list = body["list"] as? [String: Any]
            noteList(me.list, of: session.name)
            logList(session.name, me.list)
            let removed = before.subtracting(Self.listDevices(me.list))
            for d in removed { me.devices[d] = nil }
            accounts[session.name] = me
            endSessions(of: removed, except: nil, reason: "device_removed")
            // The account's other phones and its friends hear of the new list (protocol §5).
            if let d = session.device { announceList(of: session.name, except: d) }
            return (200, ["version": Self.listVersion(me.list)])
        case ("POST", "account") where path == "/v1/account/delete":
            for (token, s) in sessions where s.name == session.name {
                ended[token] = "account_deleted"
                sessions[token] = nil
            }
            for (token, name) in endedAccount where name == session.name {
                ended[token] = "account_deleted"
                endedAccount[token] = nil
            }
            accounts[session.name] = nil
            byID[me.id] = nil
            // Its memberships read `accepted` from now on, its requests included (the server's
            // deletion, devices.go).
            for id in conversations.keys { conversations[id]?.requests[me.id] = nil }
            // The account's data goes with it (api §4B, §4C).
            settings[session.name] = nil
            settingsHistory[session.name] = nil
            history[session.name] = nil
            historyHeads[session.name] = nil
            forgotten[session.name] = nil
            return (200, [:])
        case ("POST", "auth") where path == "/v1/auth/sign-out":
            if let device = session.device { signedOut.insert(device) }
            sessions[auth] = nil
            return (204, nil)
        case ("DELETE", "devices") where path == "/v1/devices/me/push":
            // A Start Fresh elsewhere lands between this and the sign-out (review rx-code5).
            if endsOnPushUnregister, let device = session.device {
                endsOnPushUnregister = false
                endSessions(of: [device], except: nil, reason: "device_replaced")
            }
            return (204, nil)
        case ("GET", "account") where path == "/v1/account/settings":
            guard session.device != nil else { return error(403, "device_required") }
            guard let p = settings[session.name] else { return (200, ["revision": 0, "blob": NSNull()]) }
            return (200, ["revision": p.revision, "blob": Base64URL.encode(p.blob)])
        case ("PUT", "account") where path == "/v1/account/settings":
            guard session.device != nil else { return error(403, "device_required") }
            guard let base = (body["base"] as? NSNumber)?.uint64Value,
                  let blob = (body["blob"] as? String).flatMap(Base64URL.decode), blob.count >= 45, blob.count <= 65_536, blob.first == 1
            else { return error(400, "malformed") }
            let current = settings[session.name]?.revision ?? 0
            guard base == current else {
                if base + 1 == current, settings[session.name]?.blob == blob { return (200, ["revision": current]) }
                settingsConflicts[session.name, default: 0] += 1
                return (409, ["error": "revision_conflict", "message": "", "revision": current])
            }
            if let old = settings[session.name] { settingsHistory[session.name, default: []].append(old.blob) }
            settings[session.name] = (current + 1, blob)
            publish("settings", ["revision": current + 1], to: otherDevices(of: session.name, except: session.device))
            return (200, ["revision": current + 1])
        case ("POST", "history") where path == "/v1/history/records":
            guard session.device != nil else { return error(403, "device_required") }
            if (request.httpBody?.count ?? 0) > 4 << 20 { return error(413, "too_large") }
            guard let list = body["records"] as? [[String: Any]], !list.isEmpty, list.count <= 100 else {
                return error(400, "malformed")
            }
            var head = historyHeads[session.name] ?? 0
            var stored = 0
            for r in list {
                guard let id = (r["id"] as? String).flatMap(Base64URL.decode), id.count == 16,
                      let blob = (r["blob"] as? String).flatMap(Base64URL.decode), blob.count >= 45, blob.first == 1
                else { return error(400, "malformed") }
                guard forgotten[session.name]?.contains(id) != true, history[session.name]?.contains(where: { $0.id == id }) != true else { continue }
                head += 1
                history[session.name, default: []].append((head, id, blob))
                if historyUploader[id] == nil { historyUploader[id] = auth }
                stored += 1
            }
            historyHeads[session.name] = head
            if stored > 0 { publish("history", ["head": head], to: otherDevices(of: session.name, except: session.device)) }
            return (200, ["head": head, "floor": 0, "stored": stored])
        case ("GET", "history") where path == "/v1/history/records":
            guard session.device != nil else { return error(403, "device_required") }
            let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let after = UInt64(query.first { $0.name == "after" }?.value ?? "0") ?? 0
            let limit = Int(query.first { $0.name == "limit" }?.value ?? "200") ?? 200
            let page = (history[session.name] ?? []).filter { $0.pos > after }.prefix(limit).map {
                ["pos": $0.pos, "id": Base64URL.encode($0.id), "blob": Base64URL.encode($0.blob)] as [String: Any]
            }
            return (200, ["records": Array(page), "head": historyHeads[session.name] ?? 0, "floor": historyFloors[session.name] ?? 0])
        case ("POST", "history") where path == "/v1/history/forget":
            guard session.device != nil else { return error(403, "device_required") }
            guard let ids = (body["ids"] as? [String])?.compactMap(Base64URL.decode), !ids.isEmpty else {
                return error(400, "malformed")
            }
            // The server's forgotten-id budget is spent: nothing is forgotten (api §4C, 507).
            if forgetFull { return error(507, "history_full") }
            forgotten[session.name, default: []].formUnion(ids)
            history[session.name]?.removeAll { ids.contains($0.id) }
            return (204, nil)
        case ("GET", "account") where path == "/v1/account/profile":
            guard let p = profiles[session.name] else { return (200, ["revision": 0, "blob": NSNull(), "updated_at": NSNull()]) }
            return (200, ["revision": p.revision, "blob": Base64URL.encode(p.blob), "updated_at": nowMs()])
        case ("PUT", "account") where path == "/v1/account/profile":
            guard let base = (body["base"] as? NSNumber)?.uint64Value, let blob = (body["blob"] as? String).flatMap(Base64URL.decode),
                  blob.count >= 45, blob.count <= 163_840, blob.first == 1
            else { return error(400, "bad_request") }
            let current = profiles[session.name]?.revision ?? 0
            guard base == current else {
                if base + 1 == current, profiles[session.name]?.blob == blob { return (200, ["revision": current]) }
                return (409, ["error": "revision_conflict", "message": "", "revision": current])
            }
            profiles[session.name] = (current + 1, blob)
            if profileEvents { publish("profile", ["revision": current + 1], to: otherDevices(of: session.name, except: session.device)) }
            return (200, ["revision": current + 1])
        case ("POST", "devices") where path == "/v1/devices/me/prekeys":
            // Protocol §7 rule 2: an identical prekey is a no-op; another one over a held window
            // is refused.
            guard let device = session.device else { return error(403, "device_required") }
            var held = me.devices[device] ?? []
            for raw in body["prekeys"] as? [[String: Any]] ?? [] {
                guard let new = Self.prekey(raw) else { return error(400, "malformed") }
                if held.contains(where: { Self.prekey($0)?.pk == new.pk }) { continue }
                let overlaps = held.contains { old in
                    guard let o = Self.prekey(old) else { return false }
                    return o.prekey.notBefore < new.prekey.notAfter && new.prekey.notBefore < o.prekey.notAfter
                }
                if overlaps { return error(400, "bad_window") }
                held.append(raw)
            }
            me.devices[device] = held
            accounts[session.name] = me
            return (200, ["windows_ahead": 5])
        case ("PUT", "devices") where path == "/v1/devices/me/push":
            if let raw = request.httpBody { pushRegistrations.append(raw) }
            return (204, nil)
        case ("PUT", "devices"), ("POST", "auth"): return (204, nil)
        case ("GET", "accounts") where parts.count == 4 && parts[3] == "devices":
            guard let id = ID16(uuidString: parts[2]), let name = byID[id], let a = accounts[name] else { return error(404, "not_found") }
            let now = nowMs()
            return (200, [
                "account_id": a.id.uuidString, "handle": a.handle as Any? ?? NSNull(), "deleted": false,
                "list": hiddenLists.contains(a.id) ? NSNull() : (shownBehind.contains(a.id) ? behind[a.id] : nil) ?? a.list as Any? ?? NSNull(),
                "devices": a.devices.map { device, prekeys -> [String: Any] in
                    // The current window's prekey and the next (api §4); the fake sends the first two.
                    _ = now
                    let out = signedOut.contains(device)
                    return ["device_id": device.uuidString, "dormant": out, "signed_out": out, "prekeys": out ? [] : Array(prekeys.prefix(2))]
                },
            ])
        case ("GET", "accounts") where parts.count == 5 && parts[3] == "devices" && parts[4] == "history":
            // A deleted account's lists go with it here: the fake removes its keys at once, as the
            // server does 90 days after the deletion (review N8). A server may also serve them out
            // of order (`reversedHistory`, the trust policy's hostile-chain tests).
            guard let id = ID16(uuidString: parts[2]), let name = byID[id] else { return error(404, "not_found") }
            let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let after = UInt64(query.first { $0.name == "after" }?.value ?? "0") ?? 0
            let limit = min(100, Int(query.first { $0.name == "limit" }?.value ?? "100") ?? 100)
            let page = Array((lists[name] ?? []).filter { Self.listVersion($0) > after }.prefix(limit))
            return (200, ["lists": reversedHistory.contains(name) ? Array(page.reversed()) : page])
        case ("GET", "handles") where parts.count == 3:
            guard let a = accounts.values.first(where: { $0.handle == parts[2] }) else { return error(404, "not_found") }
            return (200, ["account_id": a.id.uuidString, "handle": parts[2]])
        case ("GET", "blocks"):
            guard session.device != nil else { return error(403, "device_required") }
            return (200, ["accounts": (blocks[session.name] ?? []).map(\.uuidString).sorted(), "restores": restores])
        case ("GET", "friends") where parts.count == 2:
            // The account's friends (api §8 "Friends"): a DM whose two members accepted each other
            // and neither of whom is still asked; an account with no handle (deleted) is left out.
            guard session.device != nil else { return error(403, "device_required") }
            guard servesFriends else { return error(404, "not_found") }
            guard let me = accounts[session.name]?.id else { return error(401, "session_invalid") }
            var friends: [[String: Any]] = []
            for c in conversations.values where !c.isGroup && c.members.contains(me) && c.requests.isEmpty {
                guard let other = c.members.first(where: { $0 != me }), hasAccepted(me, other), hasAccepted(other, me),
                      let name = byID[other], let handle = accounts[name]?.handle
                else { continue }
                friends.append(["account_id": other.uuidString, "handle": handle])
            }
            friends.sort { ($0["account_id"] as? String ?? "") < ($1["account_id"] as? String ?? "") }
            return (200, ["friends": friends])
        case ("PUT", "blocks") where parts.count == 3, ("DELETE", "blocks") where parts.count == 3:
            guard let other = ID16(uuidString: parts[2]), byID[other] != nil else { return error(404, "not_found") }
            let blocked = method == "PUT"
            let changed = blocked ? blocks[session.name, default: []].insert(other).inserted : blocks[session.name]?.remove(other) != nil
            // A block voids the envelopes still queued between the two accounts.
            if changed, blocked, modelsBlocks, let otherName = byID[other] {
                voidEnvelopes(to: session.name, from: other)
                if let mine = accounts[session.name]?.id { voidEnvelopes(to: otherName, from: mine) }
            }
            // Mirrored to the account's other devices as a `block` row (api §8).
            if changed {
                for d in otherDevices(of: session.name, except: session.device).sorted() {
                    enqueue(["kind": "block", "at": nowMs(), "account_id": other.uuidString, "blocked": blocked], to: d)
                }
            }
            return (204, nil)
        case ("POST", "reports"): return (202, ["report_id": (body["report_id"] as? String) ?? "", "status": "received"])
        case ("GET", "unread"):
            // Unscripted, the fake keeps no counts: it says nothing rather than "nothing unread".
            // It does keep read positions: once the account has read something, `reads` says where.
            guard let summary = unreadSummaries[session.name] else {
                guard let reads = accountReads[session.name], !reads.isEmpty else { return error(404, "not_found") }
                return (200, [
                    "badge": 0, "conversations": [] as [Any],
                    "reads": reads.map { ["id": $0.key.uuidString, "seq": $0.value] as [String: Any] },
                ])
            }
            return (200, summary)
        case ("GET", "queue"):
            guard let device = session.device else { return error(403, "device_required") }
            let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let after = UInt64(query.first { $0.name == "after" }?.value ?? "0") ?? 0
            let rows = (queues[device] ?? []).filter { ($0["q"] as? UInt64 ?? 0) > after }
            return (200, ["rows": rows, "head": heads[device] ?? 0, "expired_through": expired[device] ?? 0, "retired_prekeys": []])
        case ("POST", "attachments") where parts.count == 2:
            guard let conversation = (body["conversation_id"] as? String).flatMap(ID16.init(uuidString:)),
                  let size = (body["size"] as? NSNumber)?.intValue, let sha = body["sha256"] as? String
            else { return error(400, "malformed") }
            // A size within its class (api §9): image and card_image 25 MiB, video 100 MiB.
            let kind = body["kind"] as? String ?? ""
            guard ["image", "video", "card_image"].contains(kind), (1...(kind == "video" ? 100 << 20 : 25 << 20)).contains(size)
            else { return error(400, "malformed") }
            guard let c = conversations[conversation], c.members.contains(me.id) else { return error(403, "not_member") }
            if inRequest(c, me.id) {
                // The one exception (api §8, §9; owner 2026-12-07): the asker's card picture for
                // the request's one message, once, before that message. An old deploy refuses it.
                let asked = c.requests[me.id] == nil, key = conversation.uuidString + me.id.uuidString
                guard asked, kind == "card_image", !refusesRequestCardImages, !requestMessages.contains(key),
                      requestCardImages.insert(key).inserted
                else { return error(403, "request_pending") }
            }
            let id = ID16.random()
            reservedKinds.append(kind)
            attachments[id] = Attachment(conversation: conversation, owner: session.name, size: size, sha256: sha)
            return (200, [
                "attachment_id": id.uuidString,
                "upload": ["url": "https://fake.invalid/bucket/\(id.uuidString)", "method": "PUT", "headers": ["Content-Length": "\(size)"], "expires_at": nowMs() + 300_000],
            ])
        case ("POST", "attachments") where parts.count == 4 && parts[3] == "finalize":
            guard let id = ID16(uuidString: parts[2]), var a = attachments[id], a.owner == session.name else { return error(404, "not_found") }
            guard a.bytes != nil else { return error(409, "not_uploaded") }
            if a.expiresAt == nil { a.expiresAt = nowMs() + attachmentLife }
            attachments[id] = a
            return (200, ["attachment_id": id.uuidString, "size": a.size, "expires_at": a.expiresAt!])
        case ("GET", "attachments") where parts.count == 3:
            guard let id = ID16(uuidString: parts[2]), let a = attachments[id], conversations[a.conversation]?.members.contains(me.id) == true
            else { return error(404, "not_found") }
            guard let expires = a.expiresAt, expires > nowMs() else { return error(410, "gone") }
            return (200, ["url": "https://fake.invalid/bucket/\(id.uuidString)", "url_expires_at": nowMs() + 300_000, "expires_at": expires])
        case ("POST", "queue"):
            guard let device = session.device, let through = (body["through"] as? NSNumber)?.uint64Value else { return error(400, "malformed") }
            queues[device] = (queues[device] ?? []).filter { ($0["q"] as? UInt64 ?? 0) > through }
            return (200, ["acked_through": through])
        case ("POST", "bundles"):
            guard let device = session.device, let data = request.httpBody, let bundle = try? Wire.decode(Wire.BundleRequest.self, from: data),
                  var conversation = conversations[bundle.conversationID]
            else { return error(400, "malformed") }
            if let c = bundle.countdown { countdownMembers.append("start:\(c.key):\(c.durationS)") }
            if let c = bundle.countdownChange {
                countdownMembers.append(c.unsend == true ? "unsend:\(c.key)" : c.cancel == true ? "cancel:\(c.key)" : "add:\(c.key):\(c.addS ?? 0)")
            }
            if let stale = staleAnswers[bundle.conversationID], stale.times > 0 {
                staleAnswers[bundle.conversationID]?.times -= 1
                return (409, ["error": "membership_stale", "message": "", "membership_version": stale.version, "commits": stale.commits])
            }
            // api §5 check 6, for a group past its create: a bundle sealed at an older version
            // gets the commits above it (group-seen: a read queued before an add).
            if let later = extraCommits[bundle.conversationID], let head = later.last?.version, bundle.membershipVersion < head {
                let after = later.filter { $0.version > bundle.membershipVersion }.map(\.commit)
                return (409, ["error": "membership_stale", "message": "", "membership_version": head, "commits": after])
            }
            for (account, list) in behind where conversation.members.contains(account) && !bundle.excluded.contains(account)
                && bundle.envelopes.contains(where: { $0.envelopeClass == .message }) {
                guard let name = byID[account], let a = accounts[name] else { continue }
                return (409, [
                    "error": "devices_changed", "message": "",
                    "accounts": [[
                        "account_id": account.uuidString, "list": list,
                        "devices": a.devices.map { d, p in ["device_id": d.uuidString, "dormant": false, "prekeys": Array(p.prefix(2))] },
                    ]],
                ])
            }
            let key = device.uuidString + bundle.clientID.uuidString
            if var first = dedup[key] {
                // The same id with other bytes (api §5 check 4, `id_reused`): a second seal of a
                // bundle that was already in. Counted, so a test can say it never happened.
                if dedupHashes[key] != bundle.hash.data { reusedIDs += 1 }
                duplicateBundles += 1
                first["duplicate"] = true
                return (200, first)
            }
            // A DM request's sender has one `message` bundle in it until the other side accepts.
            if !conversation.isGroup, conversation.requests.contains(where: { $0.key != me.id && $0.value == me.id }),
               bundle.envelopes.contains(where: { $0.envelopeClass == .message }) {
                guard requestMessages.insert(bundle.conversationID.uuidString + me.id.uuidString).inserted else { return error(403, "request_pending") }
            }
            // A reply accepts: the sender's own request ends (api §8).
            if conversation.requests[me.id] != nil, bundle.envelopes.contains(where: { $0.envelopeClass == .message }) {
                acceptRequest(bundle.conversationID, me: me, except: device)
                conversation.requests[me.id] = nil
            }
            conversation.seq += 1
            conversations[bundle.conversationID] = conversation
            acceptedBundles += 1
            let notifies = bundle.envelopes.filter { $0.envelopeClass == .message }.map(\.notify.wireName)
            if !notifies.isEmpty { messageNotifies.append(notifies) }
            let at = nowMs()
            for e in bundle.envelopes {
                let to = accounts.first { $0.value.devices[e.deviceID] != nil }
                if modelsBlocks, let to, blocks[to.key]?.contains(me.id) == true || blocks[session.name]?.contains(to.value.id) == true {
                    continue // dropped between blocked accounts; the sender is told nothing
                }
                if modelsBlocks, let to { envelopesTo[to.key, default: []].append((e.deviceID, (heads[e.deviceID] ?? 0) + 1, bundle.clientID.uuidString)) }
                ciphertexts.append(e.ct.data)
                let envelopeRow: [String: Any] = [
                    "kind": "envelope", "seq": conversation.seq, "at": at, "conversation_id": bundle.conversationID.uuidString,
                    "sender_account": me.id.uuidString, "sender_device": device.uuidString, "client_id": bundle.clientID.uuidString,
                    "class": e.envelopeClass.wireName, "notify": e.notify.wireName, "retract_seq": bundle.retractSeq as Any? ?? NSNull(),
                    "prekey_id": Base64URL.encode(e.prekeyID.data), "enc": Base64URL.encode(e.enc.data), "ct": Base64URL.encode(e.ct.data),
                ]
                if e.deviceID == device, holdSelfCopiesForAccounts.contains(session.name) {
                    heldSelfCopyRows.append((device: e.deviceID, row: envelopeRow))
                } else {
                    enqueue(envelopeRow, to: e.deviceID)
                }
            }
            let answer: [String: Any] = ["seq": conversation.seq, "accepted_at": at, "duplicate": false]
            dedup[key] = answer
            dedupHashes[key] = bundle.hash.data
            return (200, answer)
        case (_, "conversations") where parts.count >= 3:
            guard let id = ID16(uuidString: parts[2]) else { return error(404, "not_found") }
            let tail = parts.count > 3 ? parts[3] : ""
            if method == "POST", tail == "typing" {
                // api §10: `ephemeral` envelopes to the open streams of the addressed devices,
                // dropped between blocked accounts, 1 per 3 s per device per conversation.
                guard let device = session.device, let data = request.httpBody, let c = conversations[id] else { return error(404, "not_found") }
                guard let typing = try? Wire.decode(Wire.TypingRequest.self, from: data), !typing.envelopes.isEmpty,
                      typing.envelopes.allSatisfy({ $0.envelopeClass == .ephemeral && $0.notify == .none && $0.ct.data.count == 528 })
                else { return error(400, "malformed") }
                guard c.members.contains(me.id) else { return error(403, "not_member") }
                let owners = typing.envelopes.map { e in accounts.first { $0.value.devices[e.deviceID] != nil } }
                guard owners.allSatisfy({ $0.map { c.members.contains($0.value.id) } ?? false }) else { return error(403, "forbidden") }
                let now = nowMs(), mark = device.uuidString + id.uuidString
                if let last = typingMarks[mark], now < last + 3000 {
                    typingRefused += 1
                    return (429, ["error": "rate_limited", "message": "", "retry_after_s": 3])
                }
                typingMarks[mark] = now
                for (e, owner) in zip(typing.envelopes, owners) {
                    guard let owner else { continue }
                    typingTargets.append(owner.key)
                    let blocked = blocks[session.name]?.contains(owner.value.id) == true || blocks[owner.key]?.contains(me.id) == true
                    if blocked, !relaysBlockedTyping { continue }
                    publish("typing", [
                        "conversation_id": id.uuidString, "sender_account": me.id.uuidString, "sender_device": device.uuidString,
                        "prekey_id": Base64URL.encode(e.prekeyID.data), "enc": Base64URL.encode(e.enc.data), "ct": Base64URL.encode(e.ct.data),
                    ], to: [e.deviceID])
                    typingEvents.append(["conversation_id": id.uuidString, "sender_account": me.id.uuidString, "sender_device": device.uuidString,
                        "prekey_id": Base64URL.encode(e.prekeyID.data), "enc": Base64URL.encode(e.enc.data), "ct": Base64URL.encode(e.ct.data),
                        "to": e.deviceID.uuidString])
                }
                return (202, nil)
            }
            if method == "POST", tail == "commits" {
                guard let c = (body["commit"] as? String).flatMap(Base64URL.decode), let sig = (body["sig"] as? String).flatMap(Base64URL.decode),
                      let commit = try? SignedCommit(c: c, sig: sig)
                else { return error(400, "malformed") }
                if var existing = conversations[id] {
                    // A later change to a group (protocol §10): taken when it follows the head, at
                    // the next `seq`, and queued to every member's devices, those it removed too
                    // (review round 2 §8: the fake answered "exists" to every later change).
                    let head = extraCommits[id]?.last?.version ?? 1
                    if commit.commit.op != .create, commit.commit.kind == .group {
                        guard commit.commit.predVersion == head else {
                            let after = (extraCommits[id] ?? []).filter { $0.version > commit.commit.predVersion }.map(\.commit)
                            return (409, ["error": "membership_stale", "message": "", "membership_version": head, "commits": after])
                        }
                        let before = existing.members
                        existing.seq += 1
                        existing.members = commit.commit.members.map(\.account)
                        existing.admins = Set(commit.commit.members.filter { $0.role == .admin }.map(\.account))
                        existing.requests = existing.requests.filter { existing.members.contains($0.key) }
                        if commit.commit.op == .add {
                            existing.requests.merge(groupRequests(commit.commit, added: existing.members.filter { !before.contains($0) })) { a, _ in a }
                        }
                        conversations[id] = existing
                        let row: [String: Any] = ["seq": existing.seq, "commit": body["commit"]!, "sig": body["sig"]!]
                        extraCommits[id, default: []].append((existing.seq, commit.commit.newVersion, row))
                        var told = Set<ID16>()
                        for member in before + existing.members where told.insert(member).inserted {
                            guard let name = byID[member], let a = accounts[name] else { continue }
                            for device in a.devices.keys.sorted() {
                                enqueue([
                                    "kind": "commit", "seq": existing.seq, "at": nowMs(), "conversation_id": id.uuidString,
                                    "commit": body["commit"]!, "sig": body["sig"]!,
                                ], to: device)
                            }
                        }
                        return (200, ["seq": existing.seq, "membership_version": commit.commit.newVersion, "bundle_seq": NSNull(), "duplicate": false])
                    }
                    return (409, ["error": "exists", "message": "", "commit": existing.commit["commit"]!, "sig": existing.commit["sig"]!])
                }
                let members = commit.commit.members.map(\.account)
                var created = Conversation(commit: ["seq": 1, "commit": body["commit"]!, "sig": body["sig"]!], members: members)
                created.admins = Set(commit.commit.members.filter { $0.role == .admin }.map(\.account))
                if commit.commit.kind == .group {
                    created.isGroup = true
                    created.requests = groupRequests(commit.commit, added: members)
                } else if dmRequestsAtCreate {
                    // Creating it accepts the other member, who is asked unless it accepted the
                    // creator before (a group's Accept, say).
                    for m in members where m != me.id {
                        accept(me.id, m)
                        if !hasAccepted(m, me.id) { created.requests[m] = me.id }
                    }
                } else {
                    for a in members { for b in members where a != b { accept(a, b) } }
                }
                conversations[id] = created
                for member in members {
                    guard let name = byID[member] else { continue }
                    for device in accounts[name]!.devices.keys {
                        enqueue(["kind": "commit", "seq": 1, "at": nowMs(), "conversation_id": id.uuidString, "commit": body["commit"]!, "sig": body["sig"]!], to: device)
                    }
                }
                return (200, ["seq": 1, "membership_version": 1, "bundle_seq": NSNull(), "duplicate": false])
            }
            guard let conversation = conversations[id] else { return error(404, "not_found") }
            if method == "GET", tail == "commits" {
                let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
                let after = UInt64(query.first { $0.name == "after" }?.value ?? "0") ?? 0
                let through = UInt64(query.first { $0.name == "through" }?.value ?? "") ?? .max
                let extra = (extraCommits[id] ?? []).filter { $0.version > after && $0.version <= through }.map(\.commit)
                let all = (after == 0 ? [conversation.commit] : []) + extra
                return (200, ["membership_version": (extraCommits[id]?.last?.version ?? 1), "commits": all])
            }
            if method == "GET", tail.isEmpty {
                // A DM's members are both admins, as the server's create commit makes them.
                return (200, [
                    "id": id.uuidString, "kind": conversation.isGroup ? "group" : "dm", "membership_version": extraCommits[id]?.last?.version ?? 1,
                    "last_seq": conversation.seq,
                    "muted_until": NSNull(),
                    "generation": conversation.isGroup || conversation.requests.isEmpty ? NSNull() : 1 as Any,
                    "members": conversation.members.map {
                        var member: [String: Any] = [
                            "account_id": $0.uuidString, "role": conversation.admins.contains($0) || !conversation.isGroup ? "admin" : "member",
                            "state": conversation.requests[$0] == nil ? "accepted" : "request",
                        ]
                        if let proof = conversation.proofs[$0], !stripsProofs { member["proof"] = proof }
                        return member
                    },
                ])
            }
            if method == "POST", tail == "accept" {
                // Ends this account's request: it accepts the account that asked, which hears of it
                // in a DM; its own other devices hear of it either way (api §8).
                guard conversation.members.contains(me.id) else { return error(404, "not_found") }
                // With the device's statement (api §8): kept as sent (the one who asked checks
                // it), handed on with the row, also when the request ended before it came.
                if keepsProofs, !conversation.isGroup, let proof = body["proof"] as? [String: Any] {
                    let waiting = conversation.requests[me.id] != nil
                    let first = conversation.proofs[me.id] == nil
                    conversations[id]?.proofs[me.id] = proof
                    if waiting {
                        acceptRequest(id, me: me, except: session.device, proof: proof)
                    } else if first, let asker = conversation.members.first(where: { $0 != me.id }) {
                        acceptedRow(id, me: me, to: asker, proof: proof)
                    }
                    return (200, ["proof": true])
                }
                acceptRequest(id, me: me, except: session.device)
                return (204, nil)
            }
            if method == "POST", tail == "read" {
                if let seq = (body["seq"] as? NSNumber)?.uint64Value {
                    accountReads[session.name, default: [:]][id] = max(accountReads[session.name]?[id] ?? 0, seq)
                }
                return (200, ["seq": body["seq"] as Any? ?? 0])
            }
            return (204, nil)
        default:
            return error(404, "not_found")
        }
    }
}

extension FakeServer {
    /// The device ids of a list as the wire carries it.
    static func listDevices(_ list: [String: Any]?) -> Set<ID16> {
        guard let signed = parsedList(list) else { return [] }
        return Set(signed.list.devices.map(\.deviceID))
    }

    static func listVersion(_ list: [String: Any]?) -> UInt64 { parsedList(list)?.list.version ?? 1 }

    /// The key the account's newest list is signed by.
    func headAccountKey(_ account: ID16) -> Bytes32? {
        lists.values.compactMap { Self.parsedList($0.last) }.first { $0.list.accountID == account }?.list.accountKey
    }

    static func parsedList(_ list: [String: Any]?) -> SignedDeviceList? {
        guard let dl = (list?["dl"] as? String).flatMap(Base64URL.decode), let sig = (list?["sig"] as? String).flatMap(Base64URL.decode) else { return nil }
        return try? SignedDeviceList(dl: dl, sig: sig)
    }

    static func prekey(_ raw: [String: Any]) -> SignedPrekey? {
        guard let pk = (raw["pk"] as? String).flatMap(Base64URL.decode), let sig = (raw["sig"] as? String).flatMap(Base64URL.decode) else { return nil }
        return try? SignedPrekey(pk: pk, sig: sig)
    }

    /// Ends the sessions bound to `devices`, keeping `except`, with a reason (auth §7.6).
    func endSessions(of devices: Set<ID16>, except: String?, reason: String) {
        for (token, s) in sessions where token != except {
            if let d = s.device, devices.contains(d) {
                ended[token] = reason
                if reason == "device_replaced", proofOnReplace { proofTokens.insert(token) }
                endedAccount[token] = s.name
                sessions[token] = nil
                // Its open stream ends with `revoked`, as the server's does (api §6).
                for c in streams[d]?.values ?? [:].values {
                    c.yield(Data("event: revoked\ndata: {}\n\n".utf8))
                    c.finish()
                }
                streams[d] = nil
            }
        }
    }

    /// Ends the sessions bound to `devices` with `reason` without closing or emitting `revoked` on
    /// any open stream, so tests can isolate an HTTP `device_removed` refusal on a single endpoint
    /// without racing stream-driven revocation.
    func endSessionsSilently(of devices: Set<ID16>, reason: String) {
        for (token, s) in sessions {
            if let d = s.device, devices.contains(d) {
                ended[token] = reason
                if reason == "device_replaced", proofOnReplace { proofTokens.insert(token) }
                endedAccount[token] = s.name
                sessions[token] = nil
            }
        }
    }

    /// The device ids of an account's current list.
    func devicesOf(_ name: String) -> Set<ID16> { Self.listDevices(accounts[name]?.list) }

    /// Ends an account's sessions as the server would when they expire: no reason.
    func expireSessions(of name: String) {
        for (token, s) in sessions where s.name == name { sessions[token] = nil }
    }

    func ban(_ name: String, rule: Int) { banned[name] = rule }
    func banShowsOnlyInStatus(_ name: String) { statusOnlyBans.insert(name) }
    func statusRefusesTheBan(_ name: String) { statusRefusals.insert(name) }
    func unban(_ name: String) { banned[name] = nil }
}

/// A clock a test moves.
final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var offset: UInt64 = 0
    private var frozenAt: UInt64?
    var now: UInt64 { lock.withLock { (frozenAt ?? UInt64(Date().timeIntervalSince1970 * 1000)) + offset } }
    func advance(_ seconds: Double) { lock.withLock { offset += UInt64(seconds * 1000) } }
    /// Stops the clock where it is (`advance` still moves it): what follows happens in one
    /// millisecond, as two quick taps can.
    func freeze() { lock.withLock { frozenAt = UInt64(Date().timeIntervalSince1970 * 1000) } }
}

/// Holds the engines' waits, and so the test clock, while a condition holds (`Pair.make`: a card
/// waiting for its picture's upload). Bounded: a hold that lasts `bound` seconds lets the wait go
/// on, as a real phone's clock would, so a stuck upload never hangs a test.
final class ClockHold: Sendable {
    private let condition = Mutex<(@Sendable () async -> Bool)?>(nil)
    private let held = Mutex(0)
    private let bound: Duration

    init(bound: Duration = .seconds(20)) { self.bound = bound }

    func set(_ holds: @escaping @Sendable () async -> Bool) { condition.withLock { $0 = holds } }

    /// Waits held right now: a test sees a wait reach the hold.
    var holding: Int { held.withLock { $0 } }

    /// Returns whether the wait was held.
    @discardableResult
    func wait() async -> Bool {
        guard let holds = condition.withLock({ $0 }), await holds() else { return false }
        held.withLock { $0 += 1 }
        defer { held.withLock { $0 -= 1 } }
        let deadline = ContinuousClock.now + bound
        while ContinuousClock.now < deadline, !Task.isCancelled, await holds() {
            // A poll's interval, inside a bounded wait that ends as soon as the hold is over.
            try? await Task.sleep(for: .milliseconds(5))
        }
        return true
    }
}

/// Records the waits the engine asks for, and returns at once.
final class Sleeps: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [TimeInterval] = []
    var all: [TimeInterval] { lock.withLock { values } }
    func record(_ value: TimeInterval) { lock.withLock { values.append(value) } }
}
