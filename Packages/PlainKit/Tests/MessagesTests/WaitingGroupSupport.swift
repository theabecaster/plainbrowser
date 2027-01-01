import BrowserCore
import Foundation
@testable import Messages
@testable import MessagesCore
import PlainSQLite
import Testing

struct WaitingDevice: Sendable {
    let id: ID16
    let key: DeviceKey

    init(id: ID16 = .random(), key: DeviceKey = DeviceKey()) {
        self.id = id
        self.key = key
    }
}

/// Answers for the friends and groups a test makes up; everything else is the `FakeServer`'s.
actor WaitingServer: MessagesTransport {
    struct Group {
        /// Each with its place in the chat.
        var commits: [(seq: UInt64, commit: SignedCommit)]
        var isReadable = true
        /// Has not accepted: put in by someone it does not know.
        var asked: ID16?
    }

    let base = FakeServer()
    private var lists: [ID16: [SignedDeviceList]] = [:]
    private var groups: [ID16: Group] = [:]
    private var isOffline = false
    private var refusals: [String: Int] = [:]
    private var areCommitsHeld = false
    private var waitingForCommits: [CheckedContinuation<Void, Never>] = []
    private(set) var commitsAsked = 0
    private var commitsAnswered = Int.max

    func show(_ shown: [SignedDeviceList], of account: ID16) { lists[account] = shown }
    func show(_ group: Group, _ id: ID16) { groups[id] = group }
    func setReadable(_ on: Bool, _ id: ID16) { groups[id]?.isReadable = on }
    func ask(_ account: ID16, _ id: ID16) { groups[id]?.asked = account }
    func add(_ commit: SignedCommit, seq: UInt64, to id: ID16) { groups[id]?.commits.append((seq, commit)) }
    /// The queue still answers, so its rows meet what cannot be fetched.
    func setOffline(_ on: Bool) { isOffline = on }

    /// `GET .../commits` gets no answer until they are let go.
    func holdCommits(_ on: Bool) {
        areCommitsHeld = on
        if !on {
            for w in waitingForCommits { w.resume() }
            waitingForCommits = []
        }
    }
    /// After so many more, `GET .../commits` gets no answer. Nil: answered again.
    func answerCommits(_ times: Int?) { commitsAnswered = times ?? .max }
    /// The server never shows this commit.
    func withhold(_ version: UInt64, of id: ID16) { groups[id]?.commits.removeAll { $0.commit.commit.newVersion == version } }

    /// A path that ends so gets this status with no code of the server's. Nil: answered again.
    func refuse(_ end: String, _ status: Int?) { refusals[end] = status }
    /// The server does not have the account: 404 `not_found`.
    func hide(_ account: ID16) { lists[account] = nil }

    static func json(_ list: SignedDeviceList) -> [String: String] { ["dl": Base64URL.encode(list.dl), "sig": Base64URL.encode(list.sig)] }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        if isOffline, request.url?.path.contains("/queue") != true { throw URLError(.notConnectedToInternet) }
        let path = request.url?.path ?? ""
        if let status = refusals.first(where: { path.hasSuffix($0.key) })?.value {
            return (Data(), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!)
        }
        if path.hasSuffix("/commits") {
            commitsAsked += 1
            guard commitsAnswered > 0 else { throw URLError(.timedOut) }
            commitsAnswered -= 1
            if areCommitsHeld { await withCheckedContinuation { waitingForCommits.append($0) } }
        }
        if let answer = answer(request) {
            let data = try JSONSerialization.data(withJSONObject: answer)
            return (data, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!)
        }
        return try await base.data(for: request)
    }

    func timedData(for request: URLRequest, forLargeRow: Bool) async throws -> (Data, HTTPURLResponse, AnswerTime) {
        if request.url?.path == "/v1/queue" { return try await base.timedData(for: request, forLargeRow: forLargeRow) }
        let (data, response) = try await data(for: request)
        return (data, response, AnswerTime(wait: .zero, transfer: .zero))
    }

    func stream(for request: URLRequest) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, any Error>) {
        if isOffline { throw URLError(.notConnectedToInternet) }
        return try await base.stream(for: request)
    }

    private func answer(_ request: URLRequest) -> [String: Any]? {
        let parts = (request.url?.path ?? "").split(separator: "/").map(String.init)
        guard request.httpMethod ?? "GET" == "GET", parts.count >= 3, let id = ID16(uuidString: parts[2]) else { return nil }
        let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func number(_ name: String) -> UInt64? { query.first { $0.name == name }?.value.flatMap(UInt64.init) }
        switch parts[1] {
        case "accounts":
            guard let known = lists[id], let last = known.last else { return nil }
            if parts.last == "history" { return ["lists": known.filter { $0.list.version > number("after") ?? 0 }.map(Self.json)] }
            return ["account_id": id.uuidString, "handle": "f\(id.uuidString.prefix(8).lowercased())", "deleted": false, "list": Self.json(last), "devices": [Any]()]
        case "conversations":
            guard let group = groups[id], let last = group.commits.last else { return nil }
            if parts.last == "commits" {
                let after = number("after") ?? 0, through = number("through") ?? .max
                let shown = group.commits.filter { $0.commit.commit.newVersion > after && $0.commit.commit.newVersion <= through }
                return ["membership_version": last.commit.commit.newVersion, "commits": shown.enumerated().map { i, c -> [String: Any] in
                    let bytes = group.isReadable || i > 0 ? c.commit.c : Data([0, 1, 2])
                    return ["seq": c.seq, "commit": Base64URL.encode(bytes), "sig": Base64URL.encode(c.commit.sig)]
                }]
            }
            return [
                "id": id.uuidString, "kind": "group", "membership_version": last.commit.commit.newVersion, "last_seq": last.seq,
                "muted_until": NSNull(), "generation": NSNull(),
                "members": last.commit.commit.members.map {
                    ["account_id": $0.account.uuidString, "role": $0.role == .admin ? "admin" : "member", "state": $0.account == group.asked ? "request" : "accepted"]
                },
            ]
        default: return nil
        }
    }
}

/// A phone with its store on disk, no stream and no outbox running, and a second phone of its
/// account that only the test speaks for.
struct WaitingPhone: Sendable {
    let server: WaitingServer
    let me: TestDevice
    let own: ID16
    let device: ID16
    let other: WaitingDevice
    let clock: TestClock
    let directory: URL
    var engine: MessagesEngine { me.engine }

    static func make(hold: Duration = FixedChoices.messagesQueuePageHold, shared: MessagesSharedFiles? = nil) async throws -> WaitingPhone {
        let server = WaitingServer(), clock = TestClock()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("waiting-\(UUID().uuidString)")
        let me = await TestDevice.make(
            transport: server, baseURL: Pair.base, secret: "x", directory: directory,
            // The engine's own waits, shortened: no check waits by it.
            sleep: { _ in try? await Task.sleep(for: .milliseconds(5)) }, now: { clock.now }, shared: shared, configure: { $0.queuePageHold = hold }
        )
        try await me.signUp(name: "ben", handle: "ben")
        try await me.engine.closeForTest()
        let own = try #require(await me.engine.own), other = WaitingDevice()
        let head = try #require(await me.engine.pin(of: own.account)).head
        let next = try SignedDeviceList(
            signing: DeviceListBuilder.next(after: head, adding: [(other.id, other.key.publicKey)], nowMs: clock.now),
            with: try #require(try me.secrets.accountKey(own.account))
        )
        await server.base.publishLists("ben", [next])
        let phone = WaitingPhone(server: server, me: me, own: own.account, device: own.device, other: other, clock: clock, directory: directory)
        await phone.give(phone.listRow(next, of: own.account))
        #expect(await me.engine.drainQueue())
        return phone
    }

    func stop() async {
        await me.probe.stop()
        await engine.setActive(false)
        try? FileManager.default.removeItem(at: directory)
    }

    func give(_ row: [String: any Sendable]) async { await server.base.inject(row, to: "ben") }

    func listRow(_ list: SignedDeviceList, of account: ID16) -> [String: any Sendable] {
        ["kind": "device_list", "at": clock.now, "account_id": account.uuidString, "list": WaitingServer.json(list)]
    }

    func int(_ sql: String, _ arguments: StatementArguments = []) async throws -> Int64? {
        let store = try #require(await engine.store)
        return try await store.read { db in try db.int(sql, arguments) }
    }

    func execute(_ sql: String) async throws {
        let store = try #require(await engine.store)
        try await store.write { db in try db.execute(sql: sql) }
    }

    /// The queue begins again at 1, empty.
    func beginQueueAnew() async {
        await server.base.takeBackQueue(of: device, by: .max)
        _ = await engine.drainQueue()
    }

    /// The store's files that hold `word`, the log too.
    func files(with word: String) -> [String] {
        let needle = Data(word.utf8)
        let all = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? []
        return all.filter { url in
            guard let bytes = try? Data(contentsOf: url, options: .alwaysMapped), !bytes.isEmpty else { return false }
            return bytes.withUnsafeBytes { b in needle.withUnsafeBytes { n in memmem(b.baseAddress!, b.count, n.baseAddress!, n.count) != nil } }
        }.map(\.lastPathComponent)
    }

    /// The deletion does not wait for its words to leave the log.
    func isGone(_ word: String, within seconds: Double) async -> Bool {
        (try? await eventually("the word is gone", seconds: seconds) { files(with: word).isEmpty }) != nil
    }
}

/// A group of a friend made up for it. The friend made it and put this account in from a phone in
/// their first list; everything after comes from `second`, which only their next list names.
struct WaitingGroup: Sendable {
    let phone: WaitingPhone
    let id = ID16.random()
    let ana: ID16
    let first: WaitingDevice, second = WaitingDevice()
    let accountKey: AccountKey
    let lists: [SignedDeviceList]
    private(set) var commits: [(seq: UInt64, commit: SignedCommit)]
    /// The last place in the chat.
    private(set) var seq: UInt64 = 2
    var text: String { id.uuidString }

    /// `friend`: made by this account with this phone, whose lists the server shows already.
    init(_ phone: WaitingPhone, isReadable: Bool = true, by friend: (account: ID16, phone: WaitingDevice)? = nil) async throws {
        self.phone = phone
        let now = phone.clock.now
        ana = friend?.account ?? .random()
        first = friend?.phone ?? WaitingDevice()
        accountKey = AccountKey()
        let v1 = try SignedDeviceList(
            signing: DeviceListBuilder.first(account: ana, accountKey: accountKey.publicKey, device: (first.id, first.key.publicKey), nowMs: now), with: accountKey
        )
        let v2 = try SignedDeviceList(
            signing: DeviceListBuilder.next(after: v1, adding: [(second.id, second.key.publicKey)], nowMs: now), with: accountKey
        )
        lists = [v1, v2]
        let create = try SignedCommit(
            signing: Commit(
                conversationID: id, kind: .group, predVersion: 0, predHash: .zero, op: .create, actorAccount: ana, actorDevice: first.id,
                issuedAt: now, targets: [], members: [Member(account: ana, role: .admin)]
            ), with: first.key
        )
        commits = [(1, create)]
        let add = try next(.add, phone.own, by: first)
        commits.append((2, add))
        if friend == nil { await phone.server.show([v1], of: ana) }
        await phone.server.show(.init(commits: commits, isReadable: isReadable), id)
    }

    private func next(_ op: CommitOp, _ who: ID16, by device: WaitingDevice) throws -> SignedCommit {
        let last = commits[commits.count - 1].commit
        let others = last.commit.members.filter { $0.account != who }
        let role: MemberRole? = switch op {
        case .add, .demote: .member
        case .promote: .admin
        default: nil
        }
        return try SignedCommit(
            signing: Commit(
                conversationID: id, kind: .group, predVersion: last.commit.newVersion, predHash: last.commitHash, op: op, actorAccount: ana,
                actorDevice: device.id, issuedAt: phone.clock.now, targets: [who],
                members: others + (role.map { [Member(account: who, role: $0)] } ?? [])
            ), with: device.key
        )
    }

    var hasMe: Bool { commits.last?.commit.commit.role(of: phone.own) != nil }

    func commitRow(_ c: (seq: UInt64, commit: SignedCommit)) -> [String: any Sendable] {
        [
            "kind": "commit", "seq": c.seq, "at": phone.clock.now, "conversation_id": text, "commit": Base64URL.encode(c.commit.c),
            "sig": Base64URL.encode(c.commit.sig),
        ]
    }

    var invitation: [String: any Sendable] { commitRow(commits[1]) }

    /// What the chat says before this place is not the test's.
    mutating func skip(to place: UInt64) { seq = place - 1 }

    /// The friend changes the group: this account, or `who`.
    mutating func change(_ op: CommitOp, _ who: ID16? = nil, by device: WaitingDevice? = nil) async throws -> [String: any Sendable] {
        let commit = try next(op, who ?? phone.own, by: device ?? second)
        seq += 1
        commits.append((seq, commit))
        await phone.server.add(commit, seq: seq, to: id)
        return commitRow((seq, commit))
    }

    func listRow() async -> [String: any Sendable] {
        await phone.server.show(lists, of: ana)
        return phone.listRow(lists[1], of: ana)
    }

    /// `after`: the last commit its phone knows; nil for the newest.
    mutating func envelope(
        _ body: Data, _ envelopeClass: EnvelopeClass, _ notify: Notify = .none, from account: ID16? = nil, _ device: WaitingDevice? = nil,
        after: SignedCommit? = nil, at place: UInt64? = nil
    ) throws -> [String: any Sendable] {
        let sender = device ?? second, last = after ?? commits[commits.count - 1].commit, secrets = phone.me.secrets
        let prekey = try #require(try secrets.prekeyIDs().last.flatMap { try secrets.prekey($0) })
        let now = phone.clock.now, client = Identifiers.makeClientID(nowMs: now)
        let header = EnvelopeHeader(
            envelopeClass: envelopeClass, notify: notify, conversationID: id, membershipVersion: last.commit.newVersion, membershipHash: last.commitHash,
            senderAccount: account ?? ana, senderDevice: sender.id, recipientAccount: phone.own, recipientDevice: phone.device,
            prekeyID: prekey.prekeyID, clientID: client, senderTs: now, reply: nil, bodyLen: UInt32(body.count), bodyHash: Crypto.sha256(body)
        )
        let sealed = try Envelope.seal(header: header, body: body, deviceKey: sender.key, recipientPrekey: prekey.publicKey)
        if place == nil { seq += 1 }
        return [
            "kind": "envelope", "seq": place ?? seq, "at": now, "conversation_id": text, "sender_account": header.senderAccount.uuidString,
            "sender_device": sender.id.uuidString, "client_id": client.uuidString, "class": envelopeClass.wireName, "notify": notify.wireName,
            "retract_seq": NSNull(), "prekey_id": Base64URL.encode(prekey.prekeyID.bytes),
            "enc": Base64URL.encode(sealed.enc.raw), "ct": Base64URL.encode(sealed.ct),
        ]
    }

    mutating func said(_ words: String, by device: WaitingDevice? = nil) throws -> [String: any Sendable] {
        try envelope(Data(#"{"t":"text","text":"\#(words)","mentions":[]}"#.utf8), .message, .normal, device)
    }

    mutating func named(_ name: String, by device: WaitingDevice? = nil) throws -> [String: any Sendable] {
        try envelope(BodyEncoder.groupMeta(commit: commits[commits.count - 1].commit.commitHash, name: name), .control, .none, device)
    }

    /// The account's other phone deletes the chat up to `place`: a `sync` row while the account is
    /// in the group, else only the account's record says it.
    mutating func deletedElsewhere(through place: UInt64) async throws -> [String: any Sendable]? {
        guard hasMe else {
            _ = await phone.engine.applySettings(
                ["cleared": [text: NSNumber(value: place)], "cleared_by": [text: ID16.random().uuidString]], pendingSeen: []
            )
            return nil
        }
        return try envelope(BodyEncoder.syncDeleteConversation(id, throughSeq: place, deleteID: .random()), .selfCopy, from: phone.own, phone.other)
    }

    func state() async throws -> StoredConversationState? {
        try await phone.int("SELECT state FROM conversation WHERE server_id = ?", [text]).flatMap(StoredConversationState.init(rawValue:))
    }

    func title() async throws -> String? {
        let store = try #require(await phone.engine.store), text = text
        return try await store.read { db in try String.fetchOne(db, sql: "SELECT title FROM conversation WHERE server_id = ? AND title IS NOT NULL", arguments: [text]) }
    }

    func said() async -> [String] { await phone.me.said(in: text) }

    func waiting() async throws -> (envelopes: Int64, commits: Int64) {
        (
            try await phone.int("SELECT count(*) FROM held_envelope WHERE conversation_server_id = ?", [text]) ?? 0,
            try await phone.int("SELECT count(*) FROM held_commit WHERE conversation_server_id = ?", [text]) ?? 0
        )
    }

    func failures() async throws -> [Int64] {
        let store = try #require(await phone.engine.store), text = text
        return try await store.read { db in
            try Row.fetchAll(db, sql: "SELECT result FROM receive_failure WHERE conversation_server_id = ? ORDER BY at, result", arguments: [text]).map { $0["result"] as Int64 }
        }
    }
}
