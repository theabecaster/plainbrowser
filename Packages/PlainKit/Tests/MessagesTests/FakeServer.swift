import Foundation
@testable import Messages
import MessagesCore
import Synchronization

/// A scripted server: the endpoints the engine uses, in memory. It routes sealed envelopes to
/// device queues and never opens them. A test can drop requests, lose answers, close streams and
/// replay rows.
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
        /// Requests (api §8) and who asked: a member added to a group by someone it has not
        /// accepted, or the other member of a new DM (with `dmRequestsAtCreate`).
        var requests: [ID16: ID16] = [:]
        var admins: Set<ID16> = []
        var isGroup = false
        /// Each member's accept statement as its device sent it (`{"ap", "sig"}`, api §8).
        var proofs: [ID16: [String: Any]] = [:]
    }

    /// `keepsProofs` off: a server from before proofs, which ignores the body and answers 204.
    /// `stripsProofs`: a server that takes the statement and hands on the bare state and row (the
    /// downgrade).
    var keepsProofs = true
    var stripsProofs = false
    func setKeepsProofs(_ on: Bool) { keepsProofs = on }
    func setStripsProofs(_ on: Bool) { stripsProofs = on }
    struct Proof: Sendable, Equatable {
        var ap: String
        var sig: String
        var json: [String: Any] { ["ap": ap, "sig": sig] }
    }

    func proof(of member: ID16, in conversation: ID16) -> Proof? {
        guard let p = conversations[conversation]?.proofs[member], let ap = p["ap"] as? String, let sig = p["sig"] as? String else { return nil }
        return Proof(ap: ap, sig: sig)
    }

    /// A dishonest server: `member`'s request is over though nobody accepted, with `proof` as that
    /// member's statement.
    func pretendAccepted(_ conversation: ID16, member: ID16, proof: Proof? = nil) {
        conversations[conversation]?.requests[member] = nil
        conversations[conversation]?.proofs[member] = proof?.json
    }

    func forgeAccepted(_ conversation: String, by member: String, proof: Proof? = nil, to account: String) {
        var row: [String: Any] = ["kind": "request_accepted", "at": nowMs(), "conversation_id": conversation, "account_id": member]
        if let proof { row["proof"] = proof.json }
        inject(row, to: account)
    }
    /// The server holds that `a` accepted `b` though nobody did: a DM `b` makes with `a` is then no
    /// request for `a`.
    func pretendHasAccepted(_ a: ID16, _ b: ID16) { accept(a, b) }
    func pretendRequest(_ conversation: ID16, member: ID16, from asker: ID16) {
        conversations[conversation]?.requests[member] = asker
        conversations[conversation]?.proofs[member] = nil
    }

    /// A new DM is a request for the other member until it accepts (api §8). Off by default: the
    /// other tests model DMs already accepted.
    var dmRequestsAtCreate = false
    func setDMRequestsAtCreate(_ on: Bool) { dmRequestsAtCreate = on }

    private var accounts: [String: Account] = [:]
    private var byID: [ID16: String] = [:]
    private var sessions: [String: (name: String, device: ID16?)] = [:]
    /// Use Another Device's relay (wire §4D).
    struct Join {
        var name: String
        var session: String
        var kind: Int
        var commit: String
        var enc: String?
        var blob: String?
        var expires: UInt64
        /// Order of registration: the server answers the newest answered join.
        var created = 0
    }

    private var joinCounter = 0

    private(set) var joins: [String: Join] = [:]
    private(set) var supportsJoins: Set<ID16> = []
    /// Raw JSON bodies of `PUT /v1/devices/me/push`, in order.
    private(set) var pushRegistrations: [Data] = []
    private var forgesJoinBlob = false
    func forgeJoinBlob() { forgesJoinBlob = true }
    func expireJoins() { for id in joins.keys { joins[id]?.expires = 0 } }
    func markSupportsJoins(_ device: ID16) { supportsJoins.insert(device) }
    /// An older build on every device: nothing it says marks it able to scan.
    private var ignoresJoinCapability = false
    func ignoreJoinCapability() { ignoresJoinCapability = true }
    private var conversations: [ID16: Conversation] = [:]
    /// `accepted(a, b)` as "a>b" (api §8). A DM's two members accept each other, unless
    /// `dmRequestsAtCreate`.
    private var accepted: Set<String> = []
    /// The one `message` bundle a DM request's sender may have in it (api §8), as conversation id
    /// and sender.
    private var requestMessages: Set<String> = []
    private var requestCardImages: Set<String> = []
    /// A server from before that exception: a request takes no attachment at all.
    var refusesRequestCardImages = false
    func setRefusesRequestCardImages(_ on: Bool) { refusesRequestCardImages = on }
    /// True when `me` may not reserve attachments in `c` (api §8, §9): its own membership is a
    /// request, or the DM is one for the other member, asked by `me`.
    private func inRequest(_ c: Conversation, _ me: ID16) -> Bool {
        c.requests[me] != nil || (!c.isGroup && c.requests.contains { $0.key != me && $0.value == me })
    }
    /// An accept whose `request_accepted` row never reaches the one who asked.
    var losesRequestAccepted = false
    func loseRequestAccepted(_ on: Bool) { losesRequestAccepted = on }
    private func hasAccepted(_ a: ID16, _ b: ID16) -> Bool { accepted.contains("\(a.uuidString)>\(b.uuidString)") }
    private func accept(_ a: ID16, _ b: ID16) { accepted.insert("\(a.uuidString)>\(b.uuidString)") }
    private func groupRequests(_ commit: Commit, added: [ID16]) -> [ID16: ID16] {
        var out = [ID16: ID16]()
        for m in added where m != commit.actorAccount && !hasAccepted(m, commit.actorAccount) { out[m] = commit.actorAccount }
        return out
    }
    /// `GET /v1/conversations/{id}` finds nothing for an account that was taken out, instead of the
    /// conversation as of that commit (api, "Former members").
    private var hidesFormer = false
    func setHidesFormer(_ on: Bool) { hidesFormer = on }
    /// What the server says of a group to an account that is no member of it now.
    private func formerAnswer(_ id: ID16, _ c: Conversation, _ me: ID16, _ tail: String, _ request: URLRequest) -> (Int, Any?) {
        let notFound: (Int, Any?) = (404, ["error": "not_found", "message": "not_found"])
        let chain = ([c.commit] + (extraCommits[id] ?? []).map(\.commit)).compactMap { json -> (commit: SignedCommit, json: [String: Any])? in
            guard let raw = (json["commit"] as? String).flatMap(Base64URL.decode), let sig = (json["sig"] as? String).flatMap(Base64URL.decode),
                  let commit = try? SignedCommit(c: raw, sig: sig) else { return nil }
            return (commit, json)
        }
        guard let last = chain.lastIndex(where: { $0.commit.commit.members.contains { $0.account == me } }), last + 1 < chain.count else { return notFound }
        let removal = chain[last + 1], version = removal.commit.commit.newVersion
        if tail == "commits" {
            let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let after = UInt64(query.first { $0.name == "after" }?.value ?? "0") ?? 0
            let through = min(UInt64(query.first { $0.name == "through" }?.value ?? "") ?? .max, version)
            let limit = query.first { $0.name == "limit" }?.value.flatMap(Int.init) ?? 100
            let shown = chain.filter { $0.commit.commit.newVersion > after && $0.commit.commit.newVersion <= through }.prefix(limit)
            return (200, ["membership_version": version, "commits": shown.map(\.json)])
        }
        guard tail.isEmpty, !hidesFormer else { return notFound }
        let role = chain[last].commit.commit.members.first { $0.account == me }?.role == .admin ? "admin" : "member"
        return (200, [
            "id": id.uuidString, "kind": "group", "membership_version": version, "last_seq": removal.json["seq"] ?? 0, "muted_until": NSNull(),
            "generation": NSNull(), "members": [["account_id": me.uuidString, "role": role, "state": "request"]],
        ])
    }

    /// The device's queue ends, for now, with its first commit row of this conversation.
    private var queueEnds: [ID16: ID16] = [:]
    func endQueue(of device: ID16, atFirstCommitOf conversation: ID16?) { queueEnds[device] = conversation }

    func queuedRows(of device: ID16) -> Int { queues[device]?.count ?? 0 }

    /// The database came back from a copy: the device's queue numbers are `count` behind what it
    /// already gave out, and nothing waits.
    func takeBackQueue(of device: ID16, by count: UInt64) {
        heads[device] = (heads[device] ?? 0) - min(count, heads[device] ?? 0)
        queues[device] = []
    }

    private var queues: [ID16: [[String: Any]]] = [:]
    private var heads: [ID16: UInt64] = [:]
    private var streams: [ID16: [UUID: AsyncThrowingStream<Data, any Error>.Continuation]] = [:]
    private var dedup: [String: [String: Any]] = [:]
    private(set) var profiles: [String: (revision: UInt64, blob: Data)] = [:]
    private(set) var ended: [String: String] = [:]
    /// The account of each session another device ended: a later deletion turns its reason into
    /// `account_deleted` (auth §7.7).
    private var endedAccount: [String: String] = [:]
    /// Kept after the session ends, so `requests(forAccount:)` still attributes requests that carry
    /// an ended token.
    private var tokenAccounts: [String: String] = [:]
    /// Sessions a Start Fresh ends get "proof" (auth §7.8) while this is on.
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
    /// A token an earlier Start Fresh ended: the server names it a proof for `name`'s account.
    func endAsProof(_ token: String, of name: String) {
        ended[token] = "device_replaced"
        proofTokens.insert(token)
        endedAccount[token] = name
        tokenAccounts[token] = name
    }
    private(set) var proofTokens: Set<String> = [] {
        didSet { for t in proofTokens.subtracting(oldValue) { provedAt[t] = nextProofMs() } }
    }
    /// When each proof's session ended (`ended_ms`), each later than the last.
    private(set) var provedAt: [String: UInt64] = [:]
    private var lastProofMs: UInt64 = 0
    private func nextProofMs() -> UInt64 {
        lastProofMs = max(nowMs(), lastProofMs + 1)
        return lastProofMs
    }
    /// Each Start Fresh's `ended` list as sent (nil: absent).
    private(set) var replaceEnded: [[String]?] = []
    /// Listed as dormant and signed out.
    private(set) var signedOut: Set<ID16> = []
    /// A phone no one has opened for weeks, and its return.
    func setDormant(_ device: ID16, _ on: Bool) { if on { signedOut.insert(device) } else { signedOut.remove(device) } }
    /// What `GET .../devices` lists for `device` from now on.
    func setPrekeys(_ name: String, _ device: ID16, _ prekeys: [SignedPrekey]) {
        accounts[name]?.devices[device] = prekeys.map { ["pk": Base64URL.encode($0.pk), "sig": Base64URL.encode($0.sig)] }
    }
    /// Long keeping (api §6). Off: a server that does not know `keep_long`.
    private(set) var keepsLong = false
    func setKeepsLong(_ on: Bool) { keepsLong = on }
    private(set) var longDevices: Set<ID16> = []
    struct PrekeyUpload: Sendable {
        let account: String, keepLong: Bool, keys: [SignedPrekey], taken: Bool
    }
    /// Every upload that reached the server, in order, refused ones too.
    private(set) var prekeyUploads: [PrekeyUpload] = []
    func prekeyUploads(of name: String) -> [PrekeyUpload] { prekeyUploads.filter { $0.account == name } }
    private var prekeyStoredAt: [Data: UInt64] = [:]
    private var refusesReplacements = false
    func refuseReplacements(_ on: Bool) { refusesReplacements = on }
    private var watermarks: [ID16: [ID16: UInt64]] = [:]
    private static let dayMs: UInt64 = 86_400_000

    /// The keys held for windows that have not ended, in order.
    func liveWindows(_ name: String, _ device: ID16) -> [SignedPrekey] {
        let now = nowMs()
        return (accounts[name]?.devices[device] ?? []).compactMap(Self.prekey).filter { $0.prekey.notAfter > now }.sorted { $0.prekey.notBefore < $1.prekey.notBefore }
    }

    private func offered(_ prekeys: [[String: Any]]) -> [[String: Any]] {
        let now = nowMs()
        let held = prekeys.filter { raw in Self.prekey(raw).map { $0.prekey.notAfter > now } ?? true }
        let sorted = (held.isEmpty ? prekeys : held).sorted { (Self.prekey($0)?.prekey.notBefore ?? 0) < (Self.prekey($1)?.prekey.notBefore ?? 0) }
        return Array(sorted.prefix(2))
    }

    /// Before each new row and each page: a key whose window ended gets the last place that can be
    /// sealed to it. Only with long keeping here: the other tests never saw a list.
    private func markEndedKeys(_ device: ID16) -> [SignedPrekey] {
        guard keepsLong, let account = accounts.values.first(where: { $0.devices[device] != nil }) else { return [] }
        let now = nowMs()
        let ended = (account.devices[device] ?? []).compactMap(Self.prekey).filter { $0.prekey.notAfter + 600_000 <= now }
        for p in ended where watermarks[device]?[p.prekey.prekeyID] == nil { watermarks[device, default: [:]][p.prekey.prekeyID] = heads[device] ?? 0 }
        return ended
    }

    private var namesNoRetired = false
    /// A server whose pages never name a retired key.
    func setNamesNoRetired(_ on: Bool) { namesNoRetired = on }

    private func retired(_ device: ID16, acked: UInt64) -> [[String: Any]] {
        let now = nowMs()
        return markEndedKeys(device).compactMap { p -> [String: Any]? in
            let days = (now - p.prekey.notAfter) / Self.dayMs, mark = watermarks[device]?[p.prekey.prekeyID] ?? 0
            guard !namesNoRetired, days < 31 || (days < 183 && longDevices.contains(device) && mark > acked) else { return nil }
            return ["prekey_id": Base64URL.encode(p.prekey.prekeyID.bytes), "watermark": mark]
        }
    }

    /// Protocol §7 rule 2: stored whole or not at all. An identical prekey is a no-op; another one
    /// over a held window is refused, but for a key far ahead and a day old of a device that asks.
    private func takePrekeys(_ raws: [[String: Any]], long: Bool, device: ID16, held: [[String: Any]]) -> (held: [[String: Any]], code: String?) {
        let now = nowMs()
        var out = held, stored = prekeyStoredAt
        for raw in raws {
            guard let new = Self.prekey(raw) else { return (held, "malformed") }
            if out.contains(where: { Self.prekey($0)?.pk == new.pk }) { continue }
            if let at = out.firstIndex(where: { raw in
                guard let o = Self.prekey(raw) else { return false }
                return o.prekey.notBefore < new.prekey.notAfter && new.prekey.notBefore < o.prekey.notAfter
            }) {
                guard long, !refusesReplacements, let old = Self.prekey(out[at]), old.prekey.notBefore == new.prekey.notBefore,
                      new.prekey.notBefore > now + 14 * Self.dayMs, (stored[old.pk] ?? 0) + Self.dayMs <= now
                else { return (held, "bad_window") }
                out.remove(at: at)
            }
            out.append(raw)
            stored[new.pk] = now
        }
        if long, out.compactMap(Self.prekey).filter({ $0.prekey.notAfter > now }).count > 27 { return (held, "bad_window") }
        prekeyStoredAt = stored
        return (out, nil)
    }

    func hasCurrentPrekey(_ name: String, _ device: ID16) -> Bool {
        let now = nowMs()
        return (accounts[name]?.devices[device] ?? []).contains { raw in Self.prekey(raw).map { $0.prekey.notBefore <= now && now < $0.prekey.notAfter } ?? false }
    }
    var banned: [String: Int] = [:]
    /// Their ban shows only in the status answer: nothing else is refused, so no refusal makes the
    /// phone ask for the status by itself.
    private var statusOnlyBans: Set<String> = []
    /// A broken server: the status call itself refuses these banned accounts.
    private var statusRefusals: Set<String> = []
    private(set) var settings: [String: (revision: UInt64, blob: Data)] = [:]
    private(set) var history: [String: [(pos: UInt64, id: Data, blob: Data)]] = [:]
    private(set) var historyUploader: [Data: String] = [:]
    /// Refused uploads included.
    private(set) var historyUploadAttempts: [Data] = []
    private var historyHeads: [String: UInt64] = [:]
    private var forgotten: [String: Set<Data>] = [:]
    private var historyFloors: [String: UInt64] = [:]
    private var settingsHistory: [String: [Data]] = [:]
    /// Settings writes answered 409 (a stale base), by account name.
    private(set) var settingsConflicts: [String: Int] = [:]
    private var lists: [String: [[String: Any]]] = [:]
    /// A retired key signs nothing ever again, for any account.
    private var retiredKeys: Set<Bytes32> = []
    /// A malicious server that rolls an account back.
    private var takesRetiredLists = false
    func takeRetiredLists() { takesRetiredLists = true }
    private func signedByRetiredKey(_ list: Any?) -> Bool {
        if takesRetiredLists { return false }
        guard let key = Self.parsedList(list as? [String: Any])?.list.accountKey else { return false }
        return retiredKeys.contains(key)
    }
    private var accountReads: [String: [ID16: UInt64]] = [:]
    private var expired: [ID16: UInt64] = [:]
    private(set) var blocks: [String: Set<ID16>] = [:]
    private(set) var restores: UInt64 = 0
    /// Off: a server from before the `profile` event (api §4A).
    private(set) var profileEvents = true
    func sendProfileEvents(_ on: Bool) { profileEvents = on }

    /// Serves the account's previous settings blob again under a newer revision.
    func rollBackSettings(_ name: String) {
        guard let old = settingsHistory[name]?.last, let current = settings[name] else { return }
        settings[name] = (current.revision + 1, old)
    }

    func writeSettings(_ name: String, _ blob: Data) {
        if let old = settings[name] { settingsHistory[name, default: []].append(old.blob) }
        settings[name] = ((settings[name]?.revision ?? 0) + 1, blob)
    }

    /// Requests whose path contains the key fail in transport, this many times.
    var failures: [String: Int] = [:]
    var rawAnswers: [String: Data] = [:]
    func answerRaw(_ path: String, _ body: Data) { rawAnswers[path] = body }
    var timeouts: [String: Int] = [:]
    /// Requests whose method and path contain the key are applied, then their answer is lost.
    var lostAnswers: [String: Int] = [:]
    /// By method and path; answered this many times.
    var refusals: [String: (count: Int, status: Int, code: String)] = [:]
    var refusalWaits: [String: Double] = [:]
    var refusalAccounts: [String: String] = [:]
    private(set) var requests: [String] = []
    private(set) var signOutTokens: [String] = []
    private var requestsBy: [String: [String]] = [:]
    private var requestsByAccount: [String: [String]] = [:]
    private(set) var streamConnects = 0
    private(set) var acceptedBundles = 0
    /// The `retract_seq` of each accepted unsend.
    private(set) var acceptedRetracts: [UInt64] = []
    private(set) var duplicateBundles = 0
    /// The `notify` values of each accepted bundle's `message` envelopes: what the server would
    /// push on. Bundles without one, such as receipts, are left out.
    private(set) var messageNotifies: [[String]] = []
    /// Bundles that came again under a taken id with other bytes (`id_reused`).
    private(set) var reusedIDs = 0
    /// The countdown members bundles carried, in order: "start:<key>:<s>", "add:<key>:<s>",
    /// "cancel:<key>", "unsend:<key>".
    private(set) var countdownMembers: [String] = []
    /// In arrival order, recorded before holds.
    private(set) var postedBundleClientIDs: [ID16] = []
    var sendsDateHeader = true
    func setSendsDateHeader(_ on: Bool) { sendsDateHeader = on }
    /// Accounts whose own self copies are buffered until `flushHeldSelfCopies()`.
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
    private(set) var ciphertexts: [Data] = []
    var nowMs: @Sendable () -> UInt64 = { UInt64(Date().timeIntervalSince1970 * 1000) }
    func useClock(_ clock: TestClock) { nowMs = { clock.now } }
    func useNow(_ now: @escaping @Sendable () -> UInt64) { nowMs = now }
    /// How long a finalized attachment lives (api §9: 30 days). Tests shorten it rather than move
    /// the clock by weeks, which would also age every prekey.
    var attachmentLife: UInt64 = 30 * 86_400_000
    func setAttachmentLife(_ seconds: Double) { attachmentLife = UInt64(seconds * 1000) }

    struct Attachment {
        var conversation: ID16
        var owner: String
        var size: Int
        var sha256: String
        var bytes: Data?
        var expiresAt: UInt64?
        /// The end of its signed address.
        var addressEnds: UInt64 = .max
        /// An upload in parts: its grid, and what is stored by start.
        var unit: Int?
        var parts: [Int: Data] = [:]
        var ends: UInt64 = .max
        var isGone = false

        var received: Int { bytes == nil ? parts.values.reduce(0) { $0 + $1.count } : size }
        var isWhole: Bool { received == size }
    }
    /// Whether this server knows uploads in parts (api §9); an older one ignores `resumable`.
    private(set) var takesParts = false
    func setTakesParts(_ on: Bool) { takesParts = on }
    /// So many finalizes find the object still being put together.
    private var assemblyAsks = 0
    func setAssemblyAsks(_ asks: Int) { assemblyAsks = asks }
    /// So many times a whole upload loses its first part before it is put together.
    private var lostParts = 0
    func loseParts(_ times: Int) { lostParts = times }
    /// Each part that was stored, and how many downloads met an object that is not final.
    private(set) var partLog: [(id: ID16, range: Range<Int>)] = []
    /// Each part that was sent, stored or not.
    private(set) var partLimits: [(bytes: Int, seconds: TimeInterval)] = []
    private(set) var notReadyAnswers = 0
    private(set) var resumableReserves = 0
    /// The most requests with a part at once.
    private(set) var partsAtOnce = (now: 0, most: 0)
    /// The most uploads in parts that were open at once, asked at each reserve.
    private(set) var openUploadsMost = 0
    /// Parts that came while a bundle was held.
    private(set) var partsBesideBundles = 0
    /// Runs before each reserve and each part is answered.
    private var beforeUploadRequest: (@Sendable () async -> Void)?
    func setBeforeUploadRequest(_ hook: @escaping @Sendable () async -> Void) { beforeUploadRequest = hook }
    func setUploadEnd(_ id: ID16, _ ends: UInt64) { attachments[id]?.ends = ends }
    func setUploadSize(_ id: ID16, _ size: Int, isWhole: Bool) {
        attachments[id]?.size = size
        if isWhole { attachments[id]?.bytes = Data(count: size) }
    }
    /// An object of Ana's put here by a test; `bytes` nil: an upload in parts still on its way.
    func putObject(_ id: ID16, _ bytes: Data?, size: Int, in conversation: ID16, expiresAt: UInt64) {
        attachments[id] = Attachment(
            conversation: conversation, owner: "ana", size: size, sha256: "", bytes: bytes, expiresAt: bytes == nil ? nil : expiresAt,
            unit: bytes == nil ? 4096 : nil
        )
    }
    func setObjectEnd(_ id: ID16, _ ends: UInt64) { attachments[id]?.expiresAt = ends }
    func endUpload(_ id: ID16) { attachments[id]?.isGone = true }
    func forgetUpload(_ id: ID16) { attachments[id] = nil }

    private func refusal(_ status: Int, _ code: String) -> (Int, Any?) { (status, ["error": code, "message": code]) }

    /// The routes of an upload in parts, as the server answers them.
    private func handleParts(_ method: String, _ id: ID16, owner: String, _ request: URLRequest) -> (Int, Any?) {
        guard takesParts, var a = attachments[id], a.owner == owner, let unit = a.unit else { return refusal(404, "not_found") }
        if a.isGone || (a.expiresAt == nil && !a.isWhole && a.ends <= nowMs()) { return method == "DELETE" ? (204, nil) : refusal(410, "gone") }
        switch method {
        case "GET":
            var ranges: [[Int]] = []
            for (start, part) in a.bytes.map({ [0: $0] }) ?? a.parts where !part.isEmpty { ranges.append([start, start + part.count]) }
            return (200, [
                "attachment_id": id.uuidString, "size": a.size, "received": ranges.sorted { $0[0] < $1[0] }, "complete": a.isWhole,
                "final": a.expiresAt != nil, "unit": unit, "max": (1 << 20) / unit * unit, "ends_at": a.ends,
            ])
        case "DELETE":
            if a.expiresAt != nil { return refusal(409, "already_final") }
            a.isGone = true
            attachments[id] = a
            return (204, nil)
        default:
            let numbers = (request.value(forHTTPHeaderField: "Content-Range") ?? "").split { !$0.isNumber }.compactMap { Int($0) }
            guard numbers.count == 3, numbers[2] == a.size, let body = request.httpBody, numbers[1] < a.size, body.count == numbers[1] - numbers[0] + 1,
                  numbers[0] % unit == 0, body.count % unit == 0 || numbers[1] == a.size - 1, body.count <= 1 << 20,
                  request.value(forHTTPHeaderField: "Content-Type") == "application/octet-stream"
            else { return refusal(400, "malformed") }
            let range = numbers[0] ..< numbers[1] + 1
            if a.expiresAt == nil, a.parts[range.lowerBound] != body {
                if a.parts.contains(where: { ($0.key ..< $0.key + $0.value.count).overlaps(range) }) { return refusal(409, "part_conflict") }
                a.parts[range.lowerBound] = body
                a.ends = nowMs() + (a.received * 8 >= a.size ? 86_400_000 : 3_600_000)
                partLog.append((id, range))
            }
            attachments[id] = a
            return (200, ["received_bytes": a.received, "complete": a.isWhole])
        }
    }
    /// The first answer under each idempotency key of a reserve, with the body it answered (api §3).
    private var reserveAnswers: [String: (body: Data?, answer: [String: Any])] = [:]
    private(set) var attachments: [ID16: Attachment] = [:]
    var uploadedBytes: [Data] { attachments.values.compactMap(\.bytes) }
    private(set) var downloads: [ID16: Int] = [:]

    /// What `GET /v1/unread` answers, by account name; unscripted: 404.
    var unreadSummaries: [String: [String: Any]] = [:]
    func setUnread(_ account: String, _ summary: [String: Any]) { unreadSummaries[account] = summary }

    /// A slow link: a page of the queue or of the history log with more rows than this is cut off
    /// before it is whole.
    private var rowsCarried: [String: Int] = [:]
    func carryRows(_ most: Int?, to name: String) { rowsCarried[name] = most }
    /// A slow link the other way: a history upload with more records than this is cut off before the
    /// server has it.
    private var recordsCarried: [String: Int] = [:]
    func carryUploads(_ most: Int?, from name: String) { recordsCarried[name] = most }
    /// How many records each history upload of an account had, cut off or not.
    private var historyUploads: [String: [Int]] = [:]
    func historyUploadSizes(_ name: String) -> [Int] { historyUploads[name] ?? [] }
    func historyIDs(_ name: String) -> [Data] { history[name, default: []].map(\.id) }
    /// What an account may still write to its history in this hour, uploads and forgets together, as
    /// the server counts it. Nil: no limit.
    private var historyWritesLeft: [String: Int] = [:]
    private(set) var historyWritesRefused = 0
    func limitHistoryWrites(_ most: Int, of name: String) { historyWritesLeft[name] = most }
    /// The `limit` of each page an account asked for, by path.
    private var pageLimits: [String: [Int]] = [:]
    func pageLimits(_ path: String, of name: String) -> [Int] { pageLimits["\(name) \(path)"] ?? [] }

    /// The next downloads from the bucket are cut after this many bytes each.
    private var downloadCuts: [Int] = []
    func cutDownloads(after bytes: [Int]) { downloadCuts = bytes }
    /// Object storage that sends the whole object whatever part is asked for.
    private var ignoresRanges = false
    func ignoreRanges(_ on: Bool) { ignoresRanges = on }
    /// The size it says the whole object has, with the rest of one.
    private var claimedTotal: Int?
    func claimTotal(_ total: Int?) { claimedTotal = total }
    /// The most it sends of the rest of an object at once.
    private var longestPart = Int.max
    func sendParts(of most: Int) { longestPart = most }
    /// The `Range` of each download from the bucket, "" for the whole object.
    private(set) var ranges: [String] = []
    private(set) var bytesServed = 0
    /// Runs once with the next download's file, before the transport looks at it.
    private var beforeDownload: (@Sendable (URL) throws -> Void)?
    func beforeNextDownload(_ run: @escaping @Sendable (URL) throws -> Void) { beforeDownload = run }

    func download(
        _ request: URLRequest, limit: Int, to destination: URL, resuming: Bool, progress: @escaping @Sendable (Double) -> Void
    ) async throws -> HTTPURLResponse {
        if let run = beforeDownload {
            beforeDownload = nil
            try run(destination)
        }
        let start = resuming ? try RestOfObject.length(of: destination) : 0
        let (body, answer) = try await data(for: RestOfObject.asked(request, from: start))
        guard answer.statusCode == 200 || answer.statusCode == 206 else { return answer }
        let isRest = answer.statusCode == 206
        if isRest, RestOfObject.end(answer, from: start, total: limit) == nil { throw UnfitRange() }
        let cut = downloadCuts.isEmpty ? nil : downloadCuts.removeFirst()
        let part = body.prefix(cut ?? body.count)
        bytesServed += part.count
        if !resuming { FileManager.default.createFile(atPath: destination.path, contents: nil) }
        let file = try FileHandle(forWritingTo: destination)
        defer { try? file.close() }
        if isRest { try file.seekToEnd() } else { try file.truncate(atOffset: 0) }
        try file.write(contentsOf: part)
        if cut != nil {
            if !resuming { try? FileManager.default.removeItem(at: destination) }
            throw URLError(.networkConnectionLost)
        }
        progress(isRest ? Double(start + part.count) / Double(limit) : 1)
        return answer
    }

    /// The `bytes` beside each of them, nil where the page may have any size.
    private var pageBytes: [String: [Int?]] = [:]
    func pageBytes(_ path: String, of name: String) -> [Int?] { pageBytes["\(name) \(path)"] ?? [] }
    /// Queue rows in the answers to an account, each time they went.
    private(set) var queueRowsSent: [String: Int] = [:]
    /// As a server from before `bytes`.
    private var ignoresPageBytes = false
    func ignorePageBytes() { ignoresPageBytes = true }
    /// What the link does to an account's answers, told and not waited for. `perSecond` bytes.
    private var links: [String: (roundTrip: Duration, perSecond: Double)] = [:]
    func setLink(_ name: String, roundTrip: Duration = .milliseconds(50), perSecond: Double?) {
        links[name] = perSecond.map { (roundTrip, $0) }
    }

    func timedData(for request: URLRequest, forLargeRow: Bool) async throws -> (Data, HTTPURLResponse, AnswerTime) {
        let (data, response) = try await data(for: request)
        let link = session(request).flatMap { links[$0.name] }
        return (data, response, AnswerTime(wait: link?.roundTrip ?? .zero, transfer: .seconds(link.map { Double(data.count) / $0.perSecond } ?? 0)))
    }

    /// As many whole rows as `bytes` holds, and one at least.
    private func fitting(_ rows: [[String: Any]], _ query: [URLQueryItem]) -> [[String: Any]] {
        guard !ignoresPageBytes, let most = query.first(where: { $0.name == "bytes" })?.value.flatMap(Int.init) else { return rows }
        var size = 100
        let count = rows.prefix {
            size += ((try? JSONSerialization.data(withJSONObject: $0))?.count ?? 0) + 1
            return size <= most
        }.count
        return Array(rows.prefix(max(count, 1)))
    }

    /// When each reserve of an attachment came, on the server's clock (`useClock`).
    private(set) var reserveTimes: [UInt64] = []
    /// The silence limit of each upload to the bucket.
    private(set) var uploadTimeouts: [TimeInterval] = []
    /// The size and silence limit of each request with a body, by method and path.
    private(set) var bodyLimits: [String: [(bytes: Int, seconds: TimeInterval)]] = [:]

    /// What becomes of a bundle for its sender's own devices alone.
    enum OwnAnswer: Sendable {
        case hangs, refused(status: Int, code: String, retryAfter: Double? = nil)
        /// At once, whatever else is held or refused.
        case taken
        /// The sender never hears that it was.
        case takenInSilence
        /// Once let go, also to a sender that cut it off.
        case refusedLate(status: Int, code: String, retryAfter: Double? = nil)
    }
    private var ownAnswers: [String: (answer: OwnAnswer, device: ID16?)] = [:]
    private var heldOwn: [CheckedContinuation<Void, Never>] = []
    /// Of each bundle an account posted: whether it was for its own devices alone.
    private(set) var bundlesPosted: [String: [Bool]] = [:]
    private(set) var ownBundleChats: [ID16] = []
    /// Nil: as any other, those that hang too. `device`: only those it sends.
    func answerOwnBundles(of name: String, _ answer: OwnAnswer?, from device: ID16? = nil) {
        ownAnswers[name] = answer.map { ($0, device) }
        if answer == nil { endOwnHold() }
    }
    func endOwnHold() {
        for held in heldOwn { held.resume() }
        heldOwn = []
    }

    func fail(_ path: String, times: Int) { failures[path] = times }
    /// "GET /v1/queue" is a page alone: "/v1/queue" is an acknowledgement too.
    func timeOut(_ path: String, times: Int) { timeouts[path] = times }
    private(set) var accountFailures: [String: [String: Int]] = [:]
    func fail(_ path: String, times: Int, of name: String) { accountFailures[name, default: [:]][path] = times }
    /// Requests from one client (its `Plain-Client` header) fail: the Share extension's alone,
    /// whatever the apps ask meanwhile.
    private(set) var clientFailures: [String: [String: Int]] = [:]
    func fail(_ path: String, times: Int, by client: String) { clientFailures[client, default: [:]][path] = times }
    /// Accounts whose bundles fail in transport until released: orders deliveries.
    private var heldSenders: Set<String> = []
    func holdBundles(of name: String, _ held: Bool) { if held { heldSenders.insert(name) } else { heldSenders.remove(name) } }
    /// Requests whose "METHOD /path" contains a held key (from that account's devices, when named)
    /// wait, unanswered, until it is released. A stream's method is GET.
    private var heldPaths: [String: String?] = [:]
    private var waiting: [String: [CheckedContinuation<Void, Never>]] = [:]
    func hold(_ path: String, of name: String? = nil) { heldPaths[path] = name }
    /// Those that wait go on waiting; the next pass.
    func holdNoMore(_ path: String) { heldPaths[path] = nil }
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
    func releaseNext(_ path: String) {
        guard var list = waiting[path], !list.isEmpty else { return }
        let first = list.removeFirst()
        waiting[path] = list.isEmpty ? nil : list
        first.resume()
    }
    func waitingCount(_ path: String) -> Int { waiting[path]?.count ?? 0 }
    /// A held request the phone gave up on never arrives, once released: it had not left the phone.
    private var dropsCancelled = false
    func dropCancelledRequests() { dropsCancelled = true }
    /// The place each acknowledgement named as it left the phone, by account.
    private(set) var ackPlaces: [String: [UInt64]] = [:]
    /// Bundles with an envelope for one of these accounts wait until released: holds one message
    /// while everything else goes.
    private var heldRecipients: Set<String> = []
    func holdBundles(to name: String) { heldRecipients.insert(name) }
    func releaseBundles(to name: String) {
        heldRecipients.remove(name)
        for c in waiting.removeValue(forKey: "to:" + name) ?? [] { c.resume() }
    }
    func waitingBundles(to name: String) -> Int { waiting["to:" + name]?.count ?? 0 }
    /// Envelopes between blocked accounts are dropped, and a block voids those still queued between
    /// them, as the real server does. Off by default: the tests of a phone's own block filtering
    /// need them to arrive.
    private(set) var modelsBlocks = false
    func modelBlocks(_ on: Bool) { modelsBlocks = on }
    /// Off: a server from before `GET /v1/friends`, which answers 404.
    private(set) var servesFriends = true
    func setServesFriends(_ on: Bool) { servesFriends = on }
    /// With `modelsBlocks`: each account's envelopes, read or not, the voided ones removed.
    private var envelopesTo: [String: [(device: ID16, q: UInt64, client: String)]] = [:]
    func deliveredClients(to name: String) -> [String] { envelopesTo[name, default: []].map(\.client) }
    func queuedEnvelopes(_ account: String) -> Int {
        (accounts[account]?.devices.keys).map { $0.reduce(0) { n, d in n + (queues[d] ?? []).filter { $0["kind"] as? String == "envelope" }.count } } ?? 0
    }
    /// The client ids of every envelope queued to `device` from `sender`'s devices, in order,
    /// acknowledged ones included. One bundle sealed to several devices has the same client id on
    /// each.
    func envelopeClients(to device: ID16, from sender: String) -> [String] {
        guard let id = accounts[sender]?.id.uuidString else { return [] }
        return (allRows[device] ?? []).compactMap { row in
            row["kind"] as? String == "envelope" && row["sender_account"] as? String == id ? row["client_id"] as? String : nil
        }
    }
    /// The same envelopes as the queue rows they came in.
    func envelopeRows(to device: ID16, from sender: String) throws -> [Data] {
        guard let id = accounts[sender]?.id.uuidString else { return [] }
        return try (allRows[device] ?? []).filter { $0["kind"] as? String == "envelope" && $0["sender_account"] as? String == id }
            .map { try JSONSerialization.data(withJSONObject: $0) }
    }
    func loseAnswer(_ path: String, times: Int) { lostAnswers[path] = times }
    func garble(_ path: String, times: Int) { garbled[path] = times }
    private var garbled: [String: Int] = [:]
    private var scriptedStatuses: [Data] = []
    func answerStatus(_ json: String) { scriptedStatuses.append(Data(json.utf8)) }
    /// The next request to `path` is taken, and answered as refused.
    private var lies: [String: (Int, String)] = [:]
    func takeAndRefuse(_ path: String, status: Int, code: String) { lies[path] = (status, code) }
    /// The life a new join is said to have (`expires_in_s`), whatever the server keeps. Nil: the
    /// real 600.
    private var statedJoinLife: Int?
    func stateJoinLife(_ seconds: Int?) { statedJoinLife = seconds }
    func refuse(_ path: String, times: Int, status: Int, code: String, retryAfter: Double? = nil, forAccount account: String? = nil) {
        refusals[path] = (times, status, code)
        refusalWaits[path] = retryAfter
        refusalAccounts[path] = account
    }
    func count(_ path: String) -> Int { requests.filter { $0.contains(path) }.count }
    func refusalsLeft(_ path: String) -> Int { refusals[path]?.count ?? 0 }
    /// The requests one client made (its `Plain-Client` header): the Share extension's, apart from
    /// the app's.
    func count(_ path: String, by client: String) -> Int { (requestsBy[client] ?? []).filter { $0.contains(path) }.count }
    func exact(_ request: String) -> Int { requests.filter { $0 == request }.count }
    /// Tokens of ended sessions count too.
    func requests(forAccount name: String) -> [String] { requestsByAccount[name] ?? [] }

    func dropStreams() {
        for (_, list) in streams { for c in list.values { c.finish(throwing: URLError(.networkConnectionLost)) } }
        streams = [:]
    }

    func endStreams(with event: String, data: String = "{}") {
        for (_, list) in streams {
            for c in list.values {
                c.yield(Data("event: \(event)\ndata: \(data)\n\n".utf8))
                c.finish()
            }
        }
        streams = [:]
    }

    /// On the streams open now, which go on.
    /// Never above the head of a queue, or the phone's acknowledgement of it is refused (`skipNumbers`).
    func tellExpired(through place: UInt64) {
        let meta: [String: Any] = ["head": place, "expired_through": place, "retired_prekeys": [], "generation": streamConnects]
        for (_, list) in streams { for c in list.values { c.yield(event("meta", meta, id: nil)) } }
    }

    /// Rows this device was never told of took the next numbers.
    func skipNumbers(_ count: UInt64, of device: ID16) { heads[device, default: 0] += count }

    /// Under a new queue number.
    func replayLastEnvelope(to account: String) {
        guard let a = accounts[account], let device = a.devices.keys.first,
              let row = (allRows[device] ?? []).last(where: { $0["kind"] as? String == "envelope" })
        else { return }
        enqueue(row, to: device)
    }

    func replayEnvelope(_ client: String, to account: String) {
        for device in accounts[account]?.devices.keys.sorted() ?? [] {
            guard let row = (allRows[device] ?? []).last(where: { $0["client_id"] as? String == client }) else { continue }
            enqueue(row, to: device)
        }
    }

    private var allRows: [ID16: [[String: Any]]] = [:]

    /// A file goes in the `video` size class.
    private(set) var reservedKinds: [String] = []
    /// The server then answers 410.
    func expire(_ id: ID16) { attachments[id]?.expiresAt = 0 }
    func tamper(_ id: ID16, with bytes: Data) { attachments[id]?.bytes = bytes }
    var finalObjects: [Data] { attachments.values.filter { $0.expiresAt != nil }.compactMap(\.bytes) }

    func inject(_ row: [String: Any], to account: String) {
        for device in accounts[account]?.devices.keys.sorted() ?? [] { enqueue(row, to: device) }
    }

    /// A row the test wrote, at the conversation's next `seq`.
    func injectNext(_ conversation: ID16, _ row: [String: Any], to account: String) {
        guard var c = conversations[conversation] else { return }
        c.seq += 1
        conversations[conversation] = c
        inject(row.merging(["seq": c.seq]) { $1 }, to: account)
    }

    func injectCommit(_ conversation: ID16, commit: SignedCommit, to account: String) {
        guard var c = conversations[conversation] else { return }
        c.seq += 1
        conversations[conversation] = c
        inject([
            "kind": "commit", "seq": c.seq, "at": nowMs(), "conversation_id": conversation.uuidString,
            "commit": Base64URL.encode(commit.c), "sig": Base64URL.encode(commit.sig),
        ], to: account)
    }

    /// A server restored to an earlier point: it holds these accounts' older lists, and a `message`
    /// bundle that seals to them without naming them excluded is a 409 `devices_changed` with the
    /// older list.
    var behind: [ID16: [String: Any]] = [:]
    func changeDevices(of account: ID16, to list: SignedDeviceList?) {
        behind[account] = list.map { ["dl": Base64URL.encode($0.dl), "sig": Base64URL.encode($0.sig)] }
    }

    private var remembered: [String: [String: Any]] = [:]

    private var listLog: [String: [[String: Any]]] = [:]

    /// A hostile server.
    func reverseListHistory(_ name: String) { reversedHistory.insert(name) }
    func withholdListHistory(_ name: String) {
        lists[name] = []
        listLog[name] = []
    }
    private var reversedHistory: Set<String> = []

    /// Lists the account's own phone signed, published one after another. Devices the last one
    /// leaves out lose their prekeys. No one is told.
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
    /// `membership_stale` with these commits above the bundle's version.
    private var staleAnswers: [ID16: (times: Int, version: UInt64, commits: [[String: Any]])] = [:]

    func answerStale(_ conversation: ID16, version: UInt64, commits: [(seq: UInt64, commit: SignedCommit)], times: Int) {
        staleAnswers[conversation] = (times, version, commits.map {
            ["seq": $0.seq, "commit": Base64URL.encode($0.commit.c), "sig": Base64URL.encode($0.commit.sig)]
        })
    }

    /// Commits shown by `GET .../commits` beyond the first, with their `seq`. A hostile server may
    /// show ones it never queued.
    private var extraCommits: [ID16: [(seq: UInt64, version: UInt64, commit: [String: Any])]] = [:]

    /// `missing` are shown only by `GET .../commits`, each at the next `seq`; then `row` is queued
    /// to `account` at the `seq` after them.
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

    func seq(of conversation: ID16) -> UInt64? { conversations[conversation]?.seq }

    /// Shown only by `GET .../commits`, at the next `seq`: its row expired from the queue.
    func showCommit(_ conversation: ID16, _ commit: SignedCommit) {
        guard var c = conversations[conversation] else { return }
        c.seq += 1
        conversations[conversation] = c
        extraCommits[conversation, default: []].append((c.seq, commit.commit.newVersion, [
            "seq": c.seq, "commit": Base64URL.encode(commit.c), "sig": Base64URL.encode(commit.sig),
        ]))
    }

    func rememberList(of name: String) { remembered[name] = accounts[name]?.list }

    /// The server goes back to the list `rememberList` kept.
    /// - Parameter shown: `GET .../devices` shows the older list too (the Share extension reads
    ///   lists only there).
    func restoreList(of name: String, shown: Bool = false) {
        guard let id = accounts[name]?.id else { return }
        behind[id] = remembered[name]
        if shown { shownBehind.insert(id) }
    }
    private var shownBehind: Set<ID16> = []
    /// A server making a list up.
    func showList(of name: String, _ list: [String: Any]) {
        guard let id = accounts[name]?.id else { return }
        behind[id] = list
        shownBehind.insert(id)
    }
    func showRealList(of name: String) {
        guard let id = accounts[name]?.id else { return }
        shownBehind.remove(id)
        hiddenLists.remove(id)
    }
    /// The account's next `POST /v1/account/identity/replace` is a lie: the server answers yes,
    /// binds the device and shows the list the phone sent, but the account keeps its key and list.
    /// `before` runs first.
    func lieOnReplace(of name: String, before: @escaping @Sendable () -> Void = {}) { liesOnReplace[name] = before }
    private var liesOnReplace: [String: @Sendable () -> Void] = [:]
    private var truth: [ID16: [String: Any]] = [:]

    /// The lie ends: the account's list is the one from before it, and a device that list does not
    /// name is removed and its sessions end.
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

    func hideList(of name: String) { if let id = accounts[name]?.id { hiddenLists.insert(id) } }
    private var hiddenLists: Set<ID16> = []

    private var typingMarks: [String: UInt64] = [:]
    /// The real server drops it.
    private var relaysBlockedTyping = false
    func relayTypingBetweenBlocked(_ on: Bool) { relaysBlockedTyping = on }
    private(set) var typingRefused = 0
    private(set) var typingTargets: [String] = []
    private var typingEvents: [[String: Any]] = []

    func replayTyping(_ index: Int) {
        guard typingEvents.indices.contains(index), let to = (typingEvents[index]["to"] as? String).flatMap(ID16.init(uuidString:)) else { return }
        var data = typingEvents[index]
        data["to"] = nil
        publish("typing", data, to: [to])
    }

    /// A typing event with bytes no device can open.
    func sendGarbageTyping(to name: String, in conversation: String, from sender: String) {
        guard let a = accounts[name], let s = accounts[sender], let device = s.devices.keys.first else { return }
        publish("typing", [
            "conversation_id": conversation, "sender_account": s.id.uuidString, "sender_device": device.uuidString,
            "prekey_id": Base64URL.encode(Data(repeating: 7, count: 16)), "enc": Base64URL.encode(Data(repeating: 1, count: 32)),
            "ct": Base64URL.encode(Data(repeating: 2, count: 528)),
        ], to: a.devices.keys)
    }

    private func publish(_ name: String, _ data: [String: Any], to devices: some Sequence<ID16>) {
        for d in devices { for c in streams[d, default: [:]].values { c.yield(event(name, data, id: nil)) } }
    }

    private func otherDevices(of name: String, except device: ID16?) -> [ID16] {
        (accounts[name]?.devices.keys).map { Array($0) }?.filter { $0 != device } ?? []
    }

    /// Its `device_list` row goes to the account's own other devices and to every device that
    /// shares a conversation with it (protocol §5).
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

    func historyCount(_ name: String) -> Int { history[name]?.count ?? 0 }

    /// A repeat of the last list is not kept.
    private func noteList(_ list: [String: Any]?, of name: String) {
        guard let list, let version = Self.parsedList(list)?.list.version else { return }
        if let last = lists[name]?.last, Self.parsedList(last)?.list.version == version { return }
        lists[name, default: []].append(list)
    }

    func accountRead(_ name: String, _ conversation: ID16) -> UInt64 { accountReads[name]?[conversation] ?? 0 }

    /// The 30-day queue expiry (api §6 rule 3): the device's rows are gone, and the queue says how
    /// far with `expired_through`.
    func expireQueue(of device: ID16, through place: UInt64? = nil) {
        let end = place ?? heads[device] ?? 0
        expired[device] = end
        queues[device]?.removeAll { ($0["q"] as? UInt64 ?? 0) <= end }
    }

    /// A point-in-time restore of the database: the history log goes back to its first `keep`
    /// records, and every session and queue row is gone, so each phone signs in again as a new
    /// device.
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

    /// Every forget answers 507 `history_full`.
    private(set) var forgetFull = false
    func setForgetFull(_ full: Bool) { forgetFull = full }

    /// Past their 90 days, or not kept at the bound: a late copy is stored again.
    func expireForgotten(_ name: String) { forgotten[name] = [] }

    /// The log's trim drops every record up to `pos`; `floor` says so.
    func trimHistory(_ name: String, through pos: UInt64) {
        history[name]?.removeAll { $0.pos <= pos }
        historyFloors[name] = max(historyFloors[name] ?? 0, pos)
    }

    func dropHistory(_ name: String) {
        history[name] = []
        forgotten[name] = []
    }

    /// A server restored to an earlier copy of the log: the head goes back too, and so do ids
    /// forgotten since.
    func rollBackHistory(_ name: String, to kept: [(pos: UInt64, id: Data, blob: Data)]) {
        history[name] = kept
        historyHeads[name] = kept.last?.pos ?? 0
        historyFloors[name] = 0
        forgotten[name] = []
    }

    /// A server restored to before a forget: the records come back under new positions, their ids
    /// no longer forgotten.
    func restoreHistory(_ name: String, _ records: [(id: Data, blob: Data)]) {
        var head = historyHeads[name] ?? 0
        for r in records where history[name]?.contains(where: { $0.id == r.id }) != true {
            forgotten[name]?.remove(r.id)
            head += 1
            history[name, default: []].append((head, r.id, r.blob))
        }
        historyHeads[name] = head
    }

    /// Requests whose path contains a key are answered at once with what the server holds now, but
    /// the answer waits until released: a slow network. From that account's devices alone, when
    /// named.
    private var heldAnswerPaths: [String: String?] = [:]
    private var waitingAnswers: [String: [CheckedContinuation<Void, Never>]] = [:]
    func holdAnswers(_ path: String) { heldAnswerPaths[path] = .some(nil) }
    func holdAnswers(_ path: String, of name: String? = nil, _ held: Bool) { heldAnswerPaths[path] = held ? .some(name) : nil }
    func releaseAnswers(_ path: String) {
        heldAnswerPaths[path] = nil
        for c in waitingAnswers.removeValue(forKey: path) ?? [] { c.resume() }
    }
    /// The answer that waited longest; the others, and later ones, still wait.
    func releaseFirstAnswer(_ path: String) {
        guard waitingAnswers[path]?.isEmpty == false else { return }
        waitingAnswers[path]?.removeFirst().resume()
    }
    private var cutAnswers: Set<String> = []
    /// The one that waited longest is cut off instead.
    func cutFirstAnswer(_ path: String) {
        guard waitingAnswers[path]?.isEmpty == false else { return }
        cutAnswers.insert(path)
        releaseFirstAnswer(path)
    }
    func answersWaiting(_ path: String) -> Int { waitingAnswers[path]?.count ?? 0 }
    func stopHoldingAnswers(_ path: String) { heldAnswerPaths[path] = nil }

    // MARK: Transport

    /// Requests the server takes later, while the device hears a timeout now.
    private var deferredPaths: Set<String> = []
    private var deferred: [URLRequest] = []
    func deferRequests(_ path: String) { deferredPaths.insert(path) }
    /// Only the next one of that account.
    private var deferredOnce: [String: String] = [:]
    func deferNextRequest(_ path: String, of name: String) { deferredOnce[path] = name }
    func commitDeferred() async {
        deferredPaths = []
        let pending = deferred
        deferred = []
        for request in pending { _ = try? await answer(request) }
    }

    /// What came in the parts' own session.
    private(set) var partSession: [String] = []
    func partData(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        partSession.append("\(request.httpMethod ?? "GET") \(request.url?.path ?? "")")
        return try await data(for: request)
    }

    /// A bundle for its sender's own devices alone that is taken at once, whatever is armed.
    private func isTaken(_ request: URLRequest) -> Bool {
        guard !ownAnswers.isEmpty, request.httpMethod == "POST", request.url?.path == "/v1/bundles", let from = session(request),
              let own = ownAnswers[from.name], case .taken = own.answer, own.device == nil || own.device == from.device,
              let bundle = request.httpBody.flatMap({ try? Wire.decode(Wire.BundleRequest.self, from: $0) }), let mine = accounts[from.name]?.devices
        else { return false }
        return !bundle.envelopes.isEmpty && bundle.envelopes.allSatisfy { mine[$0.deviceID] != nil }
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        if isTaken(request) { return try await answer(request) }
        if let path = request.url?.path, deferredPaths.contains(where: { path.contains($0) }) {
            deferred.append(request)
            throw URLError(.timedOut)
        }
        if let path = request.url?.path, let name = deferredOnce[path], name == session(request)?.name {
            deferredOnce[path] = nil
            deferred.append(request)
            throw URLError(.timedOut)
        }
        let answer = try await answer(request)
        let path = request.url?.path ?? ""
        if let key = heldAnswerPaths.first(where: { path.contains($0.key) && ($0.value == nil || $0.value == session(request)?.name) })?.key {
            AnswerStart.current?.begin(length: 0, end: .now)
            await withCheckedContinuation { waitingAnswers[key, default: []].append($0) }
            if cutAnswers.remove(key) != nil { throw URLError(.timedOut) }
        }
        return answer
    }

    private func answer(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let path = request.url?.path ?? ""
        let method = request.httpMethod ?? "GET"
        requests.append("\(method) \(path)")
        if method == "POST", path == "/v1/attachments" { reserveTimes.append(nowMs()) }
        let isPart = method == "PUT" && path.hasSuffix("/parts")
        if isPart, waiting["POST /v1/bundles"]?.isEmpty == false { partsBesideBundles += 1 }
        if isPart || (method == "POST" && path == "/v1/attachments"), let beforeUploadRequest { await beforeUploadRequest() }
        if isPart { partsAtOnce = (partsAtOnce.now + 1, max(partsAtOnce.most, partsAtOnce.now + 1)) }
        defer { if isPart { partsAtOnce.now -= 1 } }
        if let body = request.httpBody { bodyLimits["\(method) \(path)", default: []].append((body.count, request.timeoutInterval)) }
        if method == "POST", path == "/v1/bundles", let body = request.httpBody,
           let bundle = try? Wire.decode(Wire.BundleRequest.self, from: body) {
            postedBundleClientIDs.append(bundle.clientID)
        }
        if let name = accountName(for: request) {
            requestsByAccount[name, default: []].append("\(method) \(path)")
            if path == "/v1/queue/ack", let body = request.httpBody, let ack = try? Wire.decode(Wire.AckRequest.self, from: body) {
                ackPlaces[name, default: []].append(ack.through)
            }
        }
        if method == "POST", path == "/v1/bundles", let name = session(request)?.name, let data = request.httpBody,
           let bundle = try? Wire.decode(Wire.BundleRequest.self, from: data), let mine = accounts[name]?.devices {
            let isOwn = !bundle.envelopes.isEmpty && bundle.envelopes.allSatisfy { mine[$0.deviceID] != nil }
            bundlesPosted[name, default: []].append(isOwn)
            if isOwn { ownBundleChats.append(bundle.conversationID) }
            if isOwn, let own = ownAnswers[name], own.device == nil || own.device == session(request)?.device {
                switch own.answer {
                case .taken:
                    let (status, body) = handle(method, path, request)
                    return respond(request, status, body)
                case .takenInSilence:
                    _ = handle(method, path, request)
                    await withCheckedContinuation { heldOwn.append($0) }
                    throw URLError(Task.isCancelled ? .cancelled : .timedOut)
                case .hangs:
                    await withCheckedContinuation { heldOwn.append($0) }
                    if Task.isCancelled { throw URLError(.cancelled) }
                case .refused(let status, let code, let wait), .refusedLate(let status, let code, let wait):
                    if case .refusedLate = own.answer { await withCheckedContinuation { heldOwn.append($0) } }
                    var body: [String: Any] = ["error": code, "message": code]
                    if let wait { body["retry_after_s"] = wait }
                    return respond(request, status, body)
                }
            }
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
            if let name = session(request)?.name {
                historyUploads[name, default: []].append(list.count)
                if let most = recordsCarried[name], list.count > most { throw URLError(.timedOut) }
            }
        }
        if let raw = rawAnswers[path] {
            return (raw, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!)
        }
        if method == "PUT", path.hasSuffix("/parts") { partLimits.append((request.httpBody?.count ?? 0, request.timeoutInterval)) }
        if let client = request.value(forHTTPHeaderField: "Plain-Client") { requestsBy[client, default: []].append("\(method) \(path)") }
        if let key = heldPaths.first(where: { "\(method) \(path)".contains($0.key) && ($0.value == nil || $0.value == session(request)?.name) })?.key {
            await withCheckedContinuation { waiting[key, default: []].append($0) }
            if dropsCancelled, Task.isCancelled { throw URLError(.cancelled) }
        }
        if path == "/v1/bundles", !heldRecipients.isEmpty, let data = request.httpBody, let b = try? Wire.decode(Wire.BundleRequest.self, from: data),
           let name = heldRecipients.first(where: { n in accounts[n].map { a in b.envelopes.contains { a.devices[$0.deviceID] != nil } } ?? false }) {
            await withCheckedContinuation { waiting["to:" + name, default: []].append($0) }
        }
        // The signed URL is the permission: no session.
        if path.hasPrefix("/bucket/"), let id = ID16(uuidString: String(path.dropFirst("/bucket/".count))) {
            if method == "PUT" { uploadTimeouts.append(request.timeoutInterval) }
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
                if let a = attachments[id], a.addressEnds <= nowMs() { return respond(request, 403, nil) }
                guard var a = attachments[id], let body = request.httpBody, body.count == a.size,
                      Crypto.sha256(body).raw.base64EncodedString() == a.sha256
                else { return respond(request, 400, nil) }
                a.bytes = body
                attachments[id] = a
                for (key, left) in lostAnswers where left > 0 && "\(method) \(path)".contains(key) {
                    lostAnswers[key] = left - 1
                    throw URLError(.timedOut)
                }
                return respond(request, 200, nil)
            }
            guard let a = attachments[id], let bytes = a.bytes else { return respond(request, 404, nil) }
            downloads[id, default: 0] += 1
            let range = request.value(forHTTPHeaderField: "Range")
            ranges.append(range ?? "")
            if !ignoresRanges, let start = range.flatMap({ Int($0.dropFirst("bytes=".count).dropLast()) }) {
                guard start < bytes.count else { return respond(request, 416, nil) }
                let part = Data(bytes.dropFirst(start).prefix(longestPart))
                let head = ["Content-Range": "bytes \(start)-\(start + part.count - 1)/\(claimedTotal ?? bytes.count)", "Content-Length": "\(part.count)"]
                return (part, HTTPURLResponse(url: request.url!, statusCode: 206, httpVersion: "HTTP/1.1", headerFields: head)!)
            }
            return (bytes, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!)
        }
        if method == "GET", let name = session(request)?.name,
           let limit = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "limit" })?.value.flatMap(Int.init) {
            pageLimits["\(name) \(path)", default: []].append(limit)
            let bytes = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "bytes" }?.value.flatMap(Int.init)
            pageBytes["\(name) \(path)", default: []].append(bytes)
        }
        for (key, left) in failures where left > 0 && path.contains(key) {
            failures[key] = left - 1
            throw URLError(.notConnectedToInternet)
        }
        for (key, left) in timeouts where left > 0 && "\(method) \(path)".contains(key) {
            timeouts[key] = left - 1
            throw URLError(.timedOut)
        }
        if let name = session(request)?.name {
            for (key, left) in accountFailures[name] ?? [:] where left > 0 && "\(method) \(path)".contains(key) {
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
        for (key, r) in refusals where r.count > 0 && "\(method) \(path)".contains(key)
            && (refusalAccounts[key] == nil || refusalAccounts[key] == session(request)?.name) {
            refusals[key] = (r.count - 1, r.status, r.code)
            var body: [String: Any] = ["error": r.code, "message": r.code]
            if let wait = refusalWaits[key] { body["retry_after_s"] = wait }
            return respond(request, r.status, body)
        }
        if method == "POST", path == "/v1/history/records" || path == "/v1/history/forget", let name = session(request)?.name,
           let left = historyWritesLeft[name] {
            guard left > 0 else {
                historyWritesRefused += 1
                return respond(request, 429, ["error": "rate_limited", "message": "", "retry_after_s": 3_600])
            }
            historyWritesLeft[name] = left - 1
        }
        let (status, body) = handle(method, path, request)
        if method == "GET", let name = session(request)?.name, let most = rowsCarried[name], let page = body as? [String: Any],
           let rows = (page["rows"] ?? page["records"]) as? [Any], rows.count > most {
            throw URLError(.timedOut)
        }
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
        // What is published while the stream is held does not reach it.
        if let key = heldPaths.first(where: { "GET \(path)".contains($0.key) && ($0.value == nil || $0.value == session(request)?.name) })?.key {
            await withCheckedContinuation { waiting[key, default: []].append($0) }
        }
        for (key, left) in failures where left > 0 && path.contains(key) {
            failures[key] = left - 1
            throw URLError(.notConnectedToInternet)
        }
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
        guard after <= heads[device] ?? 0 else {
            let (data, response) = respond(request, 400, ["error": "ack_ahead", "message": ""])
            return (response, AsyncThrowingStream { $0.yield(data); $0.finish() })
        }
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

    private func accountName(for request: URLRequest) -> String? {
        if let name = session(request)?.name { return name }
        guard let header = request.value(forHTTPHeaderField: "Authorization"), header.hasPrefix("Bearer ") else { return nil }
        let token = String(header.dropFirst(7))
        return endedAccount[token] ?? tokenAccounts[token]
    }

    /// Ends `me`'s request in `id`, if it has one (api §8): the account that asked hears of it in a
    /// DM, and `me`'s other devices either way. `POST …/accept` and a reply's `message` bundle both
    /// do it.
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

    private func acceptedRow(_ id: ID16, me: Account, to asker: ID16, proof: [String: Any]?) {
        guard !losesRequestAccepted, let name = byID[asker], let a = accounts[name] else { return }
        var row: [String: Any] = ["kind": "request_accepted", "at": nowMs(), "conversation_id": id.uuidString, "account_id": me.id.uuidString]
        if let proof, !stripsProofs { row["proof"] = proof }
        for device in a.devices.keys.sorted() { enqueue(row, to: device) }
    }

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

    /// The next message envelope queued for `name`, or for that one device of theirs, carries these
    /// members instead, on the stream and in the queue alike.
    private var damages: [String: (members: [String: String], device: ID16?)] = [:]
    func damageNextMessage(to name: String, _ members: [String: String], device: ID16? = nil) { damages[name] = (members, device) }
    /// The next message envelope reaches `name`'s streams cut off; the queue has it whole.
    private var cuts: Set<String> = []
    func cutNextMessage(to name: String) { cuts.insert(name) }

    private func enqueue(_ row: [String: Any], to device: ID16) {
        _ = markEndedKeys(device)
        let q = (heads[device] ?? 0) + 1
        heads[device] = q
        var row = row
        row["q"] = q
        var isCut = false
        if row["class"] as? String == "message", let name = accounts.first(where: { $0.value.devices[device] != nil })?.key {
            if let damage = damages[name], damage.device == nil || damage.device == device {
                damages[name] = nil
                for (member, value) in damage.members { row[member] = value }
            }
            isCut = cuts.remove(name) != nil
        }
        queues[device, default: []].append(row)
        allRows[device, default: []].append(row)
        for c in streams[device, default: [:]].values {
            c.yield(isCut ? Data("event: row\nid: \(q)\ndata: {\"kind\":\"envelope\",\"q\":\(q),\"se\n\n".utf8) : event("row", row, id: q))
        }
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
        // As the real server: a session already gone is signed out with 204, and nothing says why.
        if method == "POST", path == "/v1/auth/sign-out",
           let auth = request.value(forHTTPHeaderField: "Authorization").map({ String($0.dropFirst(7)) }), ended[auth] != nil
        {
            return (204, nil)
        }
        if let auth = request.value(forHTTPHeaderField: "Authorization").map({ String($0.dropFirst(7)) }), let reason = ended[auth] {
            if proofTokens.contains(auth), let name = endedAccount[auth], let id = accounts[name]?.id {
                // A server that leaves the reason out of a proof.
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
            guard let device = (body["device_id"] as? String).flatMap(ID16.init(uuidString:)) else { return error(400, "malformed") }
            if path.hasSuffix("replace") { replaceEnded.append(body["ended"] as? [String]) }
            // A repeat from the device the session is bound to (a lost answer retried) changes
            // nothing.
            if session.device == device { return (200, ["version": Self.listVersion(me.list)]) }
            if signedByRetiredKey(body["list"]) { return error(400, "bad_signature") }
            // A bound session enrolls only with a list that removes its own device.
            if path == "/v1/devices", let own = session.device,
               Self.listDevices(body["list"] as? [String: Any]).contains(own) || !Self.listDevices(me.list).contains(own)
            { return error(403, "forbidden") }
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
            // Devices the new list leaves out are gone.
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
            // Every conversation of the account starts on the new device with its head commit (api
            // §4).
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
            // Its memberships read `accepted` from now on, as the real server's do.
            for id in conversations.keys { conversations[id]?.requests[me.id] = nil }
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
            // A Start Fresh elsewhere lands between this and the sign-out.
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
            return (200, ["records": fitting(page, query), "head": historyHeads[session.name] ?? 0, "floor": historyFloors[session.name] ?? 0])
        case ("POST", "history") where path == "/v1/history/forget":
            guard session.device != nil else { return error(403, "device_required") }
            guard let ids = (body["ids"] as? [String])?.compactMap(Base64URL.decode), !ids.isEmpty else {
                return error(400, "malformed")
            }
            // The budget of forgotten ids is spent (api §4C).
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
            guard let device = session.device else { return error(403, "device_required") }
            let raws = body["prekeys"] as? [[String: Any]] ?? [], asks = body["keep_long"] as? Bool ?? false
            guard (1...10).contains(raws.count) else { return error(400, "malformed") }
            let (held, code) = takePrekeys(raws, long: asks && keepsLong, device: device, held: me.devices[device] ?? [])
            prekeyUploads.append(PrekeyUpload(account: session.name, keepLong: asks, keys: raws.compactMap(Self.prekey), taken: code == nil))
            if let code { return error(400, code) }
            me.devices[device] = held
            accounts[session.name] = me
            guard asks, keepsLong else {
                longDevices.remove(device)
                return (200, ["windows_ahead": 5])
            }
            longDevices.insert(device)
            return (200, ["windows_ahead": liveWindows(session.name, device).count, "row_life_s": 15_724_800])
        case ("PUT", "devices") where path == "/v1/devices/me/push":
            if let raw = request.httpBody { pushRegistrations.append(raw) }
            return (204, nil)
        case ("PUT", "devices"), ("POST", "auth"): return (204, nil)
        case ("GET", "accounts") where parts.count == 4 && parts[3] == "devices":
            guard let id = ID16(uuidString: parts[2]), let name = byID[id], let a = accounts[name] else { return error(404, "not_found") }
            return (200, [
                "account_id": a.id.uuidString, "handle": a.handle as Any? ?? NSNull(), "deleted": false,
                "list": hiddenLists.contains(a.id) ? NSNull() : (shownBehind.contains(a.id) ? behind[a.id] : nil) ?? a.list as Any? ?? NSNull(),
                "devices": a.devices.map { device, prekeys -> [String: Any] in
                    // The current window's prekey and the next; ended ones only where nothing else is held.
                    let out = signedOut.contains(device)
                    return ["device_id": device.uuidString, "dormant": out, "signed_out": out, "prekeys": out ? [] : offered(prekeys)]
                },
            ])
        case ("GET", "accounts") where parts.count == 5 && parts[3] == "devices" && parts[4] == "history":
            // A deleted account's lists go at once here; the real server keeps them for 90 days.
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
            // A DM whose two members accepted each other, with neither still asked (api §8). An
            // account with no handle (deleted) is left out.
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
            if changed, blocked, modelsBlocks, let otherName = byID[other] {
                voidEnvelopes(to: session.name, from: other)
                if let mine = accounts[session.name]?.id { voidEnvelopes(to: otherName, from: mine) }
            }
            if changed {
                for d in otherDevices(of: session.name, except: session.device).sorted() {
                    enqueue(["kind": "block", "at": nowMs(), "account_id": other.uuidString, "blocked": blocked], to: d)
                }
            }
            return (204, nil)
        case ("POST", "reports"): return (202, ["report_id": (body["report_id"] as? String) ?? "", "status": "received"])
        case ("GET", "unread"):
            // Unscripted, it says nothing rather than "nothing unread"; `reads` names the read
            // positions it does keep.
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
            let limit = Int(query.first { $0.name == "limit" }?.value ?? "200") ?? 200
            var rows = fitting(Array((queues[device] ?? []).filter { ($0["q"] as? UInt64 ?? 0) > after }.prefix(limit)), query)
            if let ends = queueEnds[device]?.uuidString,
               let last = rows.firstIndex(where: { $0["kind"] as? String == "commit" && $0["conversation_id"] as? String == ends }) {
                rows = Array(rows[...last])
                queueRowsSent[session.name, default: 0] += rows.count
                return (200, ["rows": rows, "head": rows[last]["q"] ?? 0, "expired_through": expired[device] ?? 0, "retired_prekeys": []])
            }
            queueRowsSent[session.name, default: 0] += rows.count
            return (200, ["rows": rows, "head": heads[device] ?? 0, "expired_through": expired[device] ?? 0, "retired_prekeys": retired(device, acked: after)])
        case ("POST", "attachments") where parts.count == 2:
            let idempotencyKey = session.name + (request.value(forHTTPHeaderField: "Idempotency-Key") ?? UUID().uuidString)
            if let first = reserveAnswers[idempotencyKey] {
                return first.body == request.httpBody ? (200, first.answer) : error(409, "idempotency_conflict")
            }
            guard let conversation = (body["conversation_id"] as? String).flatMap(ID16.init(uuidString:)),
                  let size = (body["size"] as? NSNumber)?.intValue, let sha = body["sha256"] as? String
            else { return error(400, "malformed") }
            // api §9: image and card_image 25 MiB, video 100 MiB.
            let kind = body["kind"] as? String ?? ""
            guard ["image", "video", "card_image"].contains(kind), (1...(kind == "video" ? 100 << 20 : 25 << 20)).contains(size)
            else { return error(400, "malformed") }
            guard let c = conversations[conversation], c.members.contains(me.id) else { return error(403, "not_member") }
            if inRequest(c, me.id) {
                // The one exception (api §8, §9): the asker's card picture for the request's one
                // message, once, before that message.
                let asked = c.requests[me.id] == nil, key = conversation.uuidString + me.id.uuidString
                guard asked, kind == "card_image", !refusesRequestCardImages, !requestMessages.contains(key),
                      requestCardImages.insert(key).inserted
                else { return error(403, "request_pending") }
            }
            let id = ID16.random()
            reservedKinds.append(kind)
            if takesParts, body["resumable"] as? Bool == true {
                resumableReserves += 1
                let unit = max(4096, (size + 2047) / 2048 + 4095) / 4096 * 4096, ends = nowMs() + 3_600_000
                attachments[id] = Attachment(conversation: conversation, owner: session.name, size: size, sha256: sha, unit: unit, ends: ends)
                openUploadsMost = max(openUploadsMost, attachments.values.filter { $0.unit != nil && $0.bytes == nil && !$0.isGone }.count)
                let answer: [String: Any] = [
                    "attachment_id": id.uuidString, "expires_at": nowMs() + attachmentLife,
                    "parts": ["unit": unit, "max": (1 << 20) / unit * unit, "ends_at": ends],
                ]
                reserveAnswers[idempotencyKey] = (request.httpBody, answer)
                return (200, answer)
            }
            let addressEnds = nowMs() + 300_000
            attachments[id] = Attachment(conversation: conversation, owner: session.name, size: size, sha256: sha, addressEnds: addressEnds)
            let answer: [String: Any] = [
                "attachment_id": id.uuidString,
                "upload": ["url": "https://fake.invalid/bucket/\(id.uuidString)", "method": "PUT", "headers": ["Content-Length": "\(size)"], "expires_at": addressEnds],
            ]
            reserveAnswers[idempotencyKey] = (request.httpBody, answer)
            return (200, answer)
        case ("POST", "attachments") where parts.count == 4 && parts[3] == "finalize":
            guard let id = ID16(uuidString: parts[2]), var a = attachments[id], a.owner == session.name else { return error(404, "not_found") }
            if a.unit != nil, a.bytes == nil {
                if a.isGone { return error(410, "gone") }
                if lostParts > 0, a.isWhole {
                    lostParts -= 1
                    a.parts[0] = nil
                    attachments[id] = a
                }
                guard a.isWhole else { return error(409, "not_uploaded") }
                if assemblyAsks > 0 {
                    assemblyAsks -= 1
                    return (409, ["error": "idempotency_in_progress", "message": "", "retry_after_s": 1])
                }
                let whole = a.parts.sorted { $0.key < $1.key }.reduce(into: Data()) { $0 += $1.value }
                guard Crypto.sha256(whole).raw.base64EncodedString() == a.sha256 else {
                    attachments[id]?.isGone = true
                    return error(410, "gone")
                }
                a.bytes = whole
            }
            guard a.bytes != nil else { return error(409, "not_uploaded") }
            if a.expiresAt == nil { a.expiresAt = nowMs() + attachmentLife }
            attachments[id] = a
            return (200, ["attachment_id": id.uuidString, "size": a.size, "expires_at": a.expiresAt!])
        case ("GET", "attachments") where parts.count == 4 && parts[3] == "parts", ("PUT", "attachments") where parts.count == 4 && parts[3] == "parts",
             ("DELETE", "attachments") where parts.count == 3:
            guard let id = ID16(uuidString: parts[2]) else { return error(404, "not_found") }
            return handleParts(method, id, owner: session.name, request)
        case ("GET", "attachments") where parts.count == 3:
            guard let id = ID16(uuidString: parts[2]), let a = attachments[id], conversations[a.conversation]?.members.contains(me.id) == true
            else { return error(404, "not_found") }
            if a.unit != nil, a.expiresAt == nil, !a.isGone {
                notReadyAnswers += 1
                return error(503, "not_ready")
            }
            guard let expires = a.expiresAt, expires > nowMs() else { return error(410, "gone") }
            return (200, ["url": "https://fake.invalid/bucket/\(id.uuidString)", "url_expires_at": nowMs() + 300_000, "expires_at": expires])
        case ("POST", "queue"):
            guard let device = session.device, let through = (body["through"] as? NSNumber)?.uint64Value else { return error(400, "malformed") }
            guard through <= heads[device] ?? 0 else { return error(400, "ack_ahead") }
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
            // api §5 check 6, for a group past its create: a bundle sealed at an older version gets
            // the commits above it.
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
                        "devices": a.devices.map { d, p in ["device_id": d.uuidString, "dormant": false, "prekeys": offered(p)] },
                    ]],
                ])
            }
            let key = device.uuidString + bundle.clientID.uuidString
            if var first = dedup[key] {
                // The same id with other bytes (api §5 check 4): counted, so a test can say it
                // never happened.
                if dedupHashes[key] != bundle.hash.data { reusedIDs += 1 }
                duplicateBundles += 1
                first["duplicate"] = true
                return (200, first)
            }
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
            if let seq = bundle.retractSeq { acceptedRetracts.append(seq) }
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
                // api §10: to the open streams of the addressed devices, dropped between blocked
                // accounts, 1 per 3 s per device per conversation.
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
                    // A later change to a group (protocol §10): taken when it follows the head, and
                    // queued to every member's devices, those it removed too.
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
                    // creator before.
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
            if method == "GET", !conversation.members.contains(me.id) { return formerAnswer(id, conversation, me.id, tail, request) }
            if method == "GET", tail == "commits" {
                let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
                let after = UInt64(query.first { $0.name == "after" }?.value ?? "0") ?? 0
                let through = UInt64(query.first { $0.name == "through" }?.value ?? "") ?? .max
                let limit = query.first { $0.name == "limit" }?.value.flatMap(Int.init) ?? 100
                let extra = (extraCommits[id] ?? []).filter { $0.version > after && $0.version <= through }.map(\.commit)
                let all = (after == 0 ? [conversation.commit] : []) + extra
                return (200, ["membership_version": (extraCommits[id]?.last?.version ?? 1), "commits": Array(all.prefix(limit))])
            }
            if method == "GET", tail.isEmpty {
                guard conversation.members.contains(me.id) else { return error(404, "not_found") }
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
                guard conversation.members.contains(me.id) else { return error(404, "not_found") }
                // The device's statement (api §8) is kept as sent and handed on with the row, also
                // when the request ended before it came.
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
    static func listDevices(_ list: [String: Any]?) -> Set<ID16> {
        guard let signed = parsedList(list) else { return [] }
        return Set(signed.list.devices.map(\.deviceID))
    }

    static func listVersion(_ list: [String: Any]?) -> UInt64 { parsedList(list)?.list.version ?? 1 }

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

    func endSessions(of devices: Set<ID16>, except: String?, reason: String) {
        for (token, s) in sessions where token != except {
            if let d = s.device, devices.contains(d) {
                ended[token] = reason
                if reason == "device_replaced", proofOnReplace { proofTokens.insert(token) }
                endedAccount[token] = s.name
                sessions[token] = nil
                for c in streams[d]?.values ?? [:].values {
                    c.yield(Data("event: revoked\ndata: {}\n\n".utf8))
                    c.finish()
                }
                streams[d] = nil
            }
        }
    }

    /// No `revoked` on any open stream, so a test can prove an HTTP refusal alone is heard.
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

    func devicesOf(_ name: String) -> Set<ID16> { Self.listDevices(accounts[name]?.list) }
    func accountID(of name: String) -> ID16? { accounts[name]?.id }

    /// No reason is given.
    func expireSessions(of name: String) {
        for (token, s) in sessions where s.name == name { sessions[token] = nil }
    }

    func ban(_ name: String, rule: Int) { banned[name] = rule }
    func banShowsOnlyInStatus(_ name: String) { statusOnlyBans.insert(name) }
    func statusRefusesTheBan(_ name: String) { statusRefusals.insert(name) }
    func unban(_ name: String) { banned[name] = nil }
}

final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var offset: UInt64 = 0
    private var frozenAt: UInt64?
    var now: UInt64 { lock.withLock { (frozenAt ?? UInt64(Date().timeIntervalSince1970 * 1000)) + offset } }
    func advance(_ seconds: Double) { lock.withLock { offset += UInt64(seconds * 1000) } }
    /// `advance` still moves it: what follows happens in one millisecond, as two quick taps can.
    func freeze() { lock.withLock { frozenAt = UInt64(Date().timeIntervalSince1970 * 1000) } }
}

/// Holds the engines' waits, and so the test clock, while a condition holds. After `bound` seconds
/// the wait goes on, so a stuck upload never hangs a test.
final class ClockHold: Sendable {
    private let condition = Mutex<(@Sendable () async -> Bool)?>(nil)
    private let held = Mutex(0)
    private let bound: Duration

    init(bound: Duration = .seconds(20)) { self.bound = bound }

    func set(_ holds: @escaping @Sendable () async -> Bool) { condition.withLock { $0 = holds } }

    var holding: Int { held.withLock { $0 } }

    @discardableResult
    func wait() async -> Bool {
        guard let holds = condition.withLock({ $0 }), await holds() else { return false }
        held.withLock { $0 += 1 }
        defer { held.withLock { $0 -= 1 } }
        let deadline = ContinuousClock.now + bound
        while ContinuousClock.now < deadline, !Task.isCancelled, await holds() {
            try? await Task.sleep(for: .milliseconds(5))
        }
        return true
    }
}

final class Sleeps: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [TimeInterval] = []
    var all: [TimeInterval] { lock.withLock { values } }
    func record(_ value: TimeInterval) { lock.withLock { values.append(value) } }
}
