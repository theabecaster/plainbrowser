import CryptoKit
import Foundation
@testable import Messages
@testable import MessagesCore
import Testing

/// Messages' notifications and the Share extension's records, without iOS
/// (docs/research/messages-notifications.md §11 "Deterministic (NSE and app)").
@Suite struct NotificationsTests {
    /// A chat read by a reply in the background keeps its rows until the engine has caught up: one
    /// of a newer message may be among them, not counted yet.
    @Test func rowsOfAChatReadBehindTheServerWait() {
        var owed: Set<String> = []
        func cleared(_ read: [String], _ unread: [String: Int], connected: Bool, visible: String? = nil) -> [String] {
            NotificationRows.cleared(read: read, owed: &owed, unread: unread, connected: connected) { $0 == visible }.sorted()
        }
        #expect(cleared(["a", "b"], ["a": 0, "b": 0], connected: false) == [])
        #expect(cleared([], ["a": 0, "b": 0], connected: false) == [])
        #expect(cleared([], ["a": 0, "b": 1], connected: true) == ["a"], "a newer message came to b")
        #expect(cleared([], ["a": 0, "b": 0], connected: true) == [], "once")
        // Opened, or read while all is caught up: at once, as before.
        #expect(cleared(["a"], ["a": 0], connected: false, visible: "a") == ["a"])
        #expect(cleared(["a"], ["a": 0], connected: true) == ["a"])
    }

    static let now: UInt64 = 1_796_342_400_000

    struct Account {
        let id: ID16
        let key = AccountKey()
        let device = ID16.random()
        let deviceKey = DeviceKey()
        let head: SignedDeviceList

        init(_ n: UInt8) {
            id = ID16(Data(repeating: n, count: 16))!
            head = try! SignedDeviceList(
                signing: try! DeviceListBuilder.first(account: id, accountKey: key.publicKey, device: (device, deviceKey.publicKey), nowMs: 1), with: key
            )
        }
    }

    /// One signed-in device with its App Group folder, Keychain and snapshot.
    final class World {
        let me = Account(1), ana = Account(2), ben = Account(3)
        let prekey = PrekeyPrivate()
        let group = ID16(Data(repeating: 0xC0, count: 16))!
        let dm = ID16(Data(repeating: 0xC1, count: 16))!
        let hash = Crypto.sha256(Data("commit".utf8))
        let secrets = InMemorySecretStore(process: .app)
        let files: MessagesSharedFiles
        let folder: URL
        let pushSecret: Data
        var fetched: [UInt64: Wire.EnvelopeRow] = [:]

        init(groupMutedUntil: UInt64? = nil, dmMutedUntil: UInt64? = nil, anaBlocked: Bool = false, dmHidesMedia: Bool = false, dmHasHidden: Bool = false) throws {
            folder = FileManager.default.temporaryDirectory.appending(path: "plain-notifications-" + UUID().uuidString)
            files = MessagesSharedFiles(container: folder)
            pushSecret = try PushSecret.ensure(in: secrets)
            let key = Crypto.random32()
            try secrets.write(.snapshotKey, key)
            // The session's token: the Share extension offers nothing without one.
            try secrets.write(.session, Crypto.random32())
            try secrets.store(prekey)
            let snapshot = TrustSnapshot(
                generation: 1, generatedAt: NotificationsTests.now, accountID: me.id, deviceID: me.device, selfHandle: "me",
                contacts: [
                    .init(try ContactTrust(firstContact: ana.head), handle: "ana", name: "Ana", avatar: nil, blocked: anaBlocked),
                    .init(try ContactTrust(firstContact: ben.head), handle: "ben", name: "", avatar: nil, blocked: false),
                ],
                conversations: [
                    .init(id: dm, kind: .dm, name: nil, avatar: nil, membershipVersion: 1, membershipHash: hash,
                          members: [Member(account: me.id, role: .admin), Member(account: ana.id, role: .admin)], state: .accepted, mutedUntil: dmMutedUntil,
                          hidesMedia: dmHidesMedia, hasHidden: dmHasHidden),
                    .init(id: group, kind: .group, name: "Trip", avatar: nil, membershipVersion: 1, membershipHash: hash,
                          members: [Member(account: me.id, role: .admin), Member(account: ana.id, role: .member), Member(account: ben.id, role: .member)],
                          state: .accepted, mutedUntil: groupMutedUntil),
                ],
                selfList: me.head
            )
            try DurableFile.publish(try #require(snapshot.file(key: key)), at: files.trustSnapshot)
            try MessagesSessionFile(signedIn: true, generation: 3, accountID: me.id, deviceID: me.device).write(to: files.session)
        }

        deinit {
            // A test may have left the handoff folder read-only.
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: files.handoff.path)
            try? FileManager.default.removeItem(at: folder)
        }

        /// The app writes the snapshot again without `conversation` (left, deleted).
        /// The app writes the snapshot again with `change` made to `conversation`.
        func change(_ conversation: ID16, _ change: (inout TrustSnapshot.Conversation) -> Void) throws {
            let session = try #require(MessagesSessionFile.read(files.session))
            var snapshot = try #require(files.snapshot(secrets: secrets, session: session))
            let index = try #require(snapshot.conversations.firstIndex { $0.id == conversation })
            change(&snapshot.conversations[index])
            snapshot.generation += 1
            let key = try #require(try secrets.read(.snapshotKey))
            try DurableFile.publish(try #require(snapshot.file(key: key)), at: files.trustSnapshot)
        }

        func drop(_ conversation: ID16) throws {
            let session = try #require(MessagesSessionFile.read(files.session))
            var snapshot = try #require(files.snapshot(secrets: secrets, session: session))
            snapshot.conversations.removeAll { $0.id == conversation }
            snapshot.generation += 1
            let key = try #require(try secrets.read(.snapshotKey))
            try DurableFile.publish(try #require(snapshot.file(key: key)), at: files.trustSnapshot)
        }

        func seal(
            _ json: String, from sender: Account, in conversation: ID16, notify: Notify = .normal, class c: EnvelopeClass = .message,
            reply: ReplyTarget? = nil, key: DeviceKey? = nil, clientID: ID16? = nil
        ) throws -> SealedEnvelope {
            let body = Data(json.utf8)
            let h = EnvelopeHeader(
                envelopeClass: c, notify: notify, conversationID: conversation, membershipVersion: 1, membershipHash: hash,
                senderAccount: sender.id, senderDevice: sender.device, recipientAccount: me.id, recipientDevice: me.device,
                prekeyID: prekey.prekeyID, clientID: clientID ?? Identifiers.makeClientID(nowMs: NotificationsTests.now), senderTs: NotificationsTests.now,
                reply: reply, bodyLen: UInt32(body.count), bodyHash: Crypto.sha256(body)
            )
            return try Envelope.seal(header: h, body: body, deviceKey: key ?? sender.deviceKey, recipientPrekey: prekey.publicKey)
        }

        /// The push's `userInfo` as APNs delivers it.
        func push(_ sealed: SealedEnvelope?, k: String, conversation: ID16, s: Int = 42, rs: Int = 41, n: Int = 1, w: Int = 0, f: Int? = nil) -> [AnyHashable: Any] {
            var p: [String: Any] = ["k": k, "r": PushRef.ref(pushSecret: pushSecret, conversation: conversation), "s": s, "rs": rs]
            if k == "m" || k == "p" { p["n"] = n; p["w"] = w }
            if let f { p["f"] = f } else if let sealed {
                p["e"] = Base64URL.encode(prekey.prekeyID.bytes + sealed.enc.raw + sealed.ct)
            }
            return ["aps": ["alert": ["loc-key": "NEW_MESSAGE"], "mutable-content": 1], "p": p]
        }

        func decide(_ userInfo: [AnyHashable: Any], sound: Bool = true, passive: Bool = false) async -> NotificationDecision {
            let rows = fetched
            let processor = NotificationProcessor(secrets: secrets.view(as: .appExtension), files: files, fetch: { rows[$0] }, nowMs: { NotificationsTests.now })
            return await processor.decide(userInfo: userInfo, presentation: PushPresentation(sound: sound, passive: passive))
        }
    }

    static func text(_ t: String, mentions: [ID16] = []) -> String {
        let ids = mentions.map { "\"" + $0.uuidString + "\"" }.joined(separator: ",")
        return #"{"t":"text","text":""# + t + #"","mentions":["# + ids + "]}"
    }

    func plan(_ d: NotificationDecision) throws -> NotificationPlan {
        guard case .show(let plan) = d else { throw CancellationError() }
        return plan
    }

    // MARK: Wording and levels

    @Test func dmShowsSenderAndTextWithTheServersSound() async throws {
        let w = try World()
        let p = try plan(await w.decide(w.push(try w.seal(Self.text("See you at 8"), from: w.ana, in: w.dm), k: "m", conversation: w.dm)))
        #expect(p.title == "Ana" && p.body == "See you at 8" && p.subtitle == nil)
        #expect(p.sound && !p.passive && p.conversation == w.dm && p.sender?.handle == "ana" && p.group == nil)

        let several = try plan(await w.decide(w.push(try w.seal(Self.text("ok"), from: w.ana, in: w.dm), k: "m", conversation: w.dm, n: 4)))
        #expect(several.subtitle == "4 new")
    }

    @Test func groupNamesTheSenderInTheBodyAndCountsOthers() async throws {
        let w = try World()
        let sealed = try w.seal(Self.text("See you at 8"), from: w.ana, in: w.group)
        let p = try plan(await w.decide(w.push(sealed, k: "m", conversation: w.group, n: 9, w: 3)))
        #expect(p.title == "Trip" && p.body == "Ana: See you at 8" && p.subtitle == "Ana and 3 more · 9 new")
        // A contact without a name shows by handle.
        #expect(p.group?.name == "Trip" && p.group?.members.map(\.name) == ["ben"])
    }

    @Test func extensionNeverAddsSoundOrRaisesALevel() async throws {
        let w = try World()
        let sealed = try w.seal(Self.text("hi"), from: w.ana, in: w.dm)
        let quiet = try plan(await w.decide(w.push(sealed, k: "m", conversation: w.dm), sound: false, passive: true))
        #expect(!quiet.sound && quiet.passive && quiet.body == "hi")
    }

    @Test func mentionStandsOnlyWhenTheTextNamesThisAccount() async throws {
        let w = try World()
        let real = try w.seal(Self.text("@me are you in?", mentions: [w.me.id]), from: w.ana, in: w.group, notify: .ping)
        let p = try plan(await w.decide(w.push(real, k: "p", conversation: w.group, n: 2)))
        // A typed @username reads as the person's name, as the bubble shows it (group mentions).
        #expect(p.mentionsMe && !p.replyToMe && p.sound && !p.passive && p.subtitle == "2 mentions" && p.body == "Ana: me are you in?")

        // A ping the text does not back: shown, lowered to passive and silent, no flag.
        let forged = try w.seal(Self.text("hello all"), from: w.ana, in: w.group, notify: .ping)
        let lowered = try plan(await w.decide(w.push(forged, k: "p", conversation: w.group)))
        #expect(!lowered.mentionsMe && !lowered.sound && lowered.passive && lowered.body == "Ana: hello all")

        // A reply to this account's message stands by the signed reply target.
        let reply = try w.seal(Self.text("yes"), from: w.ana, in: w.group, notify: .ping, reply: ReplyTarget(clientID: .random(), senderAccount: w.me.id))
        let r = try plan(await w.decide(w.push(reply, k: "p", conversation: w.group)))
        #expect(r.replyToMe && !r.mentionsMe && r.sound)
    }

    // MARK: Group mentions (docs/research/group-mentions-design.md)

    static func ranged(_ t: String, _ ranges: [(ID16, Int, Int)]) -> String {
        let list = ranges.map { #"{"a":"\#($0.0.uuidString)","s":\#($0.1),"l":\#($0.2)}"# }.joined(separator: ",")
        return #"{"t":"text","text":""# + t + #"","mention_ranges":["# + list + "]}"
    }

    @Test func aNameMentionBreaksAGroupsMuteAndReadsAsTheName() async throws {
        let w = try World(groupMutedUntil: Self.now + 60_000)
        // "me" is this account's bare username (no name set): the words name it.
        let sealed = try w.seal(Self.ranged("me, you in?", [(w.me.id, 0, 2)]), from: w.ana, in: w.group, notify: .ping)
        let p = try plan(await w.decide(w.push(sealed, k: "p", conversation: w.group)))
        #expect(p.mentionsMe && p.sound && !p.passive && p.body == "Ana: me, you in?")
    }

    @Test func aRangeOverOtherWordsNeverAlertsAndKeepsItsWords() async throws {
        let w = try World(groupMutedUntil: Self.now + 60_000)
        let sealed = try w.seal(Self.ranged("pay now please", [(w.me.id, 0, 7)]), from: w.ana, in: w.group, notify: .ping)
        let p = try plan(await w.decide(w.push(sealed, k: "p", conversation: w.group)))
        #expect(!p.mentionsMe && !p.sound && p.passive && p.body == "Ana: pay now please")
        // Invisible words are never a range at all.
        let hidden = try w.seal(Self.ranged("hi\\u200B", [(w.me.id, 2, 1)]), from: w.ana, in: w.group, notify: .ping)
        let h = try plan(await w.decide(w.push(hidden, k: "p", conversation: w.group)))
        #expect(!h.mentionsMe && !h.sound)
    }

    @Test func aDMsMentionsNeverAlert() async throws {
        let w = try World()
        let ranged = try w.seal(Self.ranged("me look", [(w.me.id, 0, 2)]), from: w.ana, in: w.dm, notify: .ping)
        let p = try plan(await w.decide(w.push(ranged, k: "p", conversation: w.dm)))
        // Not a mention, and not made quieter than the DM message it is: the server's level.
        #expect(!p.mentionsMe && p.sound && !p.passive && p.body == "me look")
        // An older sender's @username in a DM: the same, a DM message as any other.
        let typed = try w.seal(Self.text("@me look", mentions: [w.me.id]), from: w.ana, in: w.dm, notify: .ping)
        let t = try plan(await w.decide(w.push(typed, k: "p", conversation: w.dm)))
        #expect(!t.mentionsMe && t.sound && !t.passive)
    }

    @Test func someoneElsesMentionReadsAsTheirCurrentName() async throws {
        let w = try World()
        // Ben set no name: "@ben" names him and reads as "ben"; "Benjamin" does not, and stays.
        let sealed = try w.seal(Self.ranged("@ben and Benjamin", [(w.ben.id, 0, 4), (w.ben.id, 9, 8)]), from: w.ana, in: w.group)
        let p = try plan(await w.decide(w.push(sealed, k: "m", conversation: w.group)))
        #expect(p.body == "Ana: ben and Benjamin" && !p.mentionsMe)
        // A mention inside an address is no mention; the address stays whole.
        let link = try w.seal(Self.ranged("https://youtube.com/@me", [(w.me.id, 20, 3)]), from: w.ana, in: w.group, notify: .ping)
        let l = try plan(await w.decide(w.push(link, k: "p", conversation: w.group)))
        #expect(!l.mentionsMe && l.body == "Ana: https://youtube.com/@me")
    }

    @Test func muteIsRespected() async throws {
        // A muted DM never interrupts, whatever the server sent.
        let dm = try World(dmMutedUntil: Self.now + 60_000)
        let a = try plan(await dm.decide(dm.push(try dm.seal(Self.text("hi"), from: dm.ana, in: dm.dm), k: "m", conversation: dm.dm)))
        #expect(!a.sound && a.passive)

        // A muted group: messages are quiet, a standing mention still notifies.
        let g = try World(groupMutedUntil: Self.now + 60_000)
        let b = try plan(await g.decide(g.push(try g.seal(Self.text("hi"), from: g.ana, in: g.group), k: "m", conversation: g.group)))
        #expect(!b.sound && b.passive)
        let ping = try g.seal(Self.text("@me now", mentions: [g.me.id]), from: g.ana, in: g.group, notify: .ping)
        let c = try plan(await g.decide(g.push(ping, k: "p", conversation: g.group)))
        #expect(c.sound && !c.passive && c.mentionsMe)

        // A mute that ended is no mute.
        let over = try World(dmMutedUntil: Self.now - 1)
        let d = try plan(await over.decide(over.push(try over.seal(Self.text("hi"), from: over.ana, in: over.dm), k: "m", conversation: over.dm)))
        #expect(d.sound && !d.passive)
    }

    @Test func reactionIsQuietAndOtherKindsUseTheirWords() async throws {
        let w = try World()
        let reaction = #"{"t":"reaction","target":""# + ID16.random().uuidString + #"","target_author":""# + w.me.id.uuidString + #"","emoji":"❤️","remove":false}"#
        let p = try plan(await w.decide(w.push(try w.seal(reaction, from: w.ana, in: w.dm, notify: .quiet), k: "m", conversation: w.dm), sound: true))
        #expect(p.body == "Reacted ❤️ to your message" && !p.sound && p.passive)

        let card = #"{"t":"card","url":"https://example.com/p/1"}"#
        let c = try plan(await w.decide(w.push(try w.seal(card, from: w.ana, in: w.dm), k: "m", conversation: w.dm)))
        #expect(c.body == "Sent a link")
        let captioned = #"{"t":"card","url":"https://example.com/p/1","text":"look\nat this"}"#
        let d = try plan(await w.decide(w.push(try w.seal(captioned, from: w.ana, in: w.dm), k: "m", conversation: w.dm)))
        #expect(d.body == "look")
    }

    // MARK: Fail closed

    @Test func anythingUnverifiableIsTheGenericRow() async throws {
        let w = try World()
        let good = try w.seal(Self.text("secret"), from: w.ana, in: w.dm)
        // Signed by another key.
        let forged = try w.seal(Self.text("secret"), from: w.ana, in: w.dm, key: DeviceKey())
        #expect(await w.decide(w.push(forged, k: "m", conversation: w.dm)) == .show(.generic))
        // The push names another conversation than the envelope.
        #expect(await w.decide(w.push(good, k: "m", conversation: w.group)) == .show(.generic))
        // No envelope and the fetch fails.
        #expect(await w.decide(w.push(nil, k: "m", conversation: w.dm, f: 18)) == .show(.generic))
        #expect(QueueRowFetch.clientHeader().hasPrefix("ios/") && QueueRowFetch.clientHeader().hasSuffix("/1"))
        // A blocked sender.
        let blocked = try World(anaBlocked: true)
        #expect(await blocked.decide(blocked.push(try blocked.seal(Self.text("x"), from: blocked.ana, in: blocked.dm), k: "m", conversation: blocked.dm)) == .show(.generic))
        // Signed out (its own row, badge 0: aPushToASignedOutDeviceIsTheSignedOutRow), a missing
        // snapshot, a missing snapshot key.
        try MessagesSessionFile(signedIn: false, generation: 4, accountID: nil, deviceID: nil).write(to: w.files.session)
        #expect(await w.decide(w.push(good, k: "m", conversation: w.dm)) == .signedOut)
        try MessagesSessionFile(signedIn: true, generation: 5, accountID: w.me.id, deviceID: w.me.device).write(to: w.files.session)
        #expect(try plan(await w.decide(w.push(good, k: "m", conversation: w.dm))).body == "secret")
        try w.secrets.delete(.snapshotKey)
        #expect(await w.decide(w.push(good, k: "m", conversation: w.dm)) == .show(.generic))
        // The generic row is passive and silent, and says nothing.
        #expect(NotificationPlan.generic.body == "New message" && !NotificationPlan.generic.sound && NotificationPlan.generic.passive)
        // A push without `p` (the owner's report push) is left as sent.
        #expect(await w.decide(["aps": ["alert": ["title": "Plain", "body": "New report"]]]) == .untouched)
    }

    @Test func fetchHintOpensTheRowOfTheDevicesOwnQueue() async throws {
        let w = try World()
        let sealed = try w.seal(Self.text("long one"), from: w.ana, in: w.dm)
        let row = #"{"kind":"envelope","q":18,"seq":42,"at":1,"conversation_id":""# + w.dm.uuidString + #"","sender_account":""# + w.ana.id.uuidString
            + #"","sender_device":""# + w.ana.device.uuidString + #"","client_id":""# + ID16.random().uuidString
            + #"","class":"message","notify":"normal","retract_seq":null,"prekey_id":""# + Base64URL.encode(w.prekey.prekeyID.bytes)
            + #"","enc":""# + Base64URL.encode(sealed.enc.raw) + #"","ct":""# + Base64URL.encode(sealed.ct) + #""}"#
        w.fetched[18] = try Wire.decode(Wire.EnvelopeRow.self, from: Data(row.utf8))
        #expect(try plan(await w.decide(w.push(nil, k: "m", conversation: w.dm, f: 18))).body == "long one")
    }

    // MARK: Filtered pushes and clearing

    @Test func clearAndUnsendChangeOnlyWhatTheyName() async throws {
        let w = try World()
        let ref = PushRef.ref(pushSecret: w.pushSecret, conversation: w.dm)
        #expect(await w.decide(w.push(nil, k: "c", conversation: w.dm, s: 40, rs: 40)) == .clear(thread: ref, through: 40))
        // A ref of no known conversation changes nothing.
        var unknown = w.push(nil, k: "c", conversation: w.dm)
        unknown["p"] = ["k": "c", "r": "AAAAAAAAAAAAAAAAAAAAAA", "s": 1, "rs": 1]
        #expect(await w.decide(unknown) == .nothing)

        // An unsend rebuilds only from the unsender's own previous message above the read position.
        func unsend(previousBy: Account, seq: Int) throws -> SealedEnvelope {
            let body = #"{"t":"unsend","target":""# + ID16.random().uuidString + #"","target_seq":42,"previous":{"seq":"# + "\(seq)"
                + #","sender":""# + previousBy.id.uuidString + #"","text":"before"}}"#
            return try w.seal(body, from: w.ana, in: w.dm, notify: .retract, class: .control)
        }
        guard case .unsend(ref, 42, let rebuilt?) = await w.decide(w.push(try unsend(previousBy: w.ana, seq: 41), k: "x", conversation: w.dm, rs: 40)) else {
            Issue.record("expected a rebuilt row")
            return
        }
        #expect(rebuilt.body == "Ana: before" && !rebuilt.sound && rebuilt.passive && rebuilt.shownSeq == 41)
        #expect(await w.decide(w.push(try unsend(previousBy: w.ben, seq: 41), k: "x", conversation: w.dm, rs: 40)) == .unsend(thread: ref, seq: 42, rebuild: nil))
        #expect(await w.decide(w.push(try unsend(previousBy: w.ana, seq: 40), k: "x", conversation: w.dm, rs: 40)) == .unsend(thread: ref, seq: 42, rebuild: nil))
        // The rows go by the signed target's place, never the push's plain `s` (round 2 minor).
        #expect(await w.decide(w.push(try unsend(previousBy: w.ben, seq: 41), k: "x", conversation: w.dm, s: 7, rs: 40)) == .unsend(thread: ref, seq: 42, rebuild: nil))
        // A forged unsend changes nothing.
        let body = #"{"t":"unsend","target":""# + ID16.random().uuidString + #"","target_seq":42}"#
        let forged = try w.seal(body, from: w.ana, in: w.dm, notify: .retract, class: .control, key: DeviceKey())
        #expect(await w.decide(w.push(forged, k: "x", conversation: w.dm)) == .nothing)
    }

    // MARK: Friend requests (kind r)

    /// A request push as the server sends it: who asks, sealed to this device.
    static func requestPush(_ w: World, from account: ID16, handle: String, in conversation: ID16, secret: Data? = nil) throws -> [AnyHashable: Any] {
        try requestPush(pushSecret: w.pushSecret, from: account, handle: handle, in: conversation, secret: secret)
    }

    static func requestPush(
        pushSecret: Data, from account: ID16, handle: String, in conversation: ID16, secret: Data? = nil, badge: Int? = nil
    ) throws -> [AnyHashable: Any] {
        var bytes = ByteWriter()
        bytes.label("plain.pushreq.v1")
        let key = SymmetricKey(data: Crypto.hmacSHA256(key: secret ?? pushSecret, bytes.data).raw)
        let json = #"{"a":""# + account.uuidString.lowercased() + #"","c":""# + conversation.uuidString.lowercased() + #"","h":""# + handle + #""}"#
        guard let sealed = try AES.GCM.seal(Data(json.utf8), using: key, authenticating: Data("plain.pushreq.v1".utf8)).combined else {
            throw CancellationError()
        }
        var aps: [String: Any] = ["alert": ["body": "New friend request"], "category": "req", "thread-id": "requests", "interruption-level": "active", "sound": "default", "mutable-content": 1]
        if let badge { aps["badge"] = badge }
        return [
            "aps": aps,
            "p": ["k": "r", "r": PushRef.ref(pushSecret: pushSecret, conversation: conversation), "s": 0, "rs": 0, "h": Base64URL.encode(sealed)],
        ]
    }

    @Test func aRequestNamesWhoAsksAndNeverTheMessage() async throws {
        let w = try World()
        let conversation = ID16.random()
        // A name this device knows; else the handle; a stranger is the handle.
        #expect(await w.decide(try Self.requestPush(w, from: w.ana.id, handle: "ana", in: conversation))
            == .request(RequestRow(body: "Ana wants to add you", requester: w.ana.id, conversation: conversation)))
        #expect(await w.decide(try Self.requestPush(w, from: w.ben.id, handle: "ben", in: conversation))
            == .request(RequestRow(body: "@ben wants to add you", requester: w.ben.id, conversation: conversation)))
        let stranger = ID16.random()
        #expect(await w.decide(try Self.requestPush(w, from: stranger, handle: "plain.zoe", in: conversation))
            == .request(RequestRow(body: "@plain.zoe wants to add you", requester: stranger, conversation: conversation)))
        // Sealed to another device: the server's own words, as sent.
        #expect(await w.decide(try Self.requestPush(w, from: w.ana.id, handle: "ana", in: conversation, secret: Data(repeating: 7, count: 32))) == .untouched)
    }

    @Test func aPushToASignedOutDeviceIsTheSignedOutRow() async throws {
        let w = try World()
        let message = w.push(try w.seal(Self.text("hi"), from: w.ana, in: w.dm), k: "m", conversation: w.dm)
        let request = try Self.requestPush(w, from: w.ana.id, handle: "ana", in: ID16.random())
        #expect(try plan(await w.decide(message)).body == "hi")
        // Signed out here before the server heard: whatever the push is, badge 0 and nothing of
        // the account (the extension's decision; the presenter's content is tested on iOS).
        try MessagesSessionFile(signedIn: false, generation: 4, accountID: nil, deviceID: nil).write(to: w.files.session)
        #expect(await w.decide(message) == .signedOut)
        #expect(await w.decide(request) == .signedOut)
        // A push that is not Messages' is left as sent.
        #expect(await w.decide(["aps": ["alert": ["body": "Report"]]]) == .untouched)
        // No session file at all (never signed in, or unreadable before first unlock): as before.
        try FileManager.default.removeItem(at: w.files.session)
        #expect(await w.decide(message) == .show(.generic))
    }

    @Test func aBlockedAskerShowsNothing() async throws {
        let w = try World(anaBlocked: true)
        #expect(await w.decide(try Self.requestPush(w, from: w.ana.id, handle: "ana", in: ID16.random())) == .nothing)
    }

    /// One rule judges a row against what its chat hides now: media made before Hide Media went
    /// on, a message made before its Hide, a row rebuilt from a message that may be hidden. A row
    /// made for the hiding (the kind only, "Hidden message") stays, and so does text under Hide
    /// Media (code-8 follow-up: no clocks, the row says what it was made with).
    @Test func aRowGoesOnlyWhenItShowsWhatItsChatHidesNow() {
        typealias Made = NotificationRows.Made
        typealias H = NotificationRows.Hiding
        let m = ID16.random(), other = ID16.random()
        let none = H(media: false, marks: [])
        let media = H(media: true, marks: [])
        let marked = H(media: false, marks: [m])
        let photo = Made(messageID: m, carriesMedia: true)
        #expect(!NotificationRows.reveals(photo, under: none))
        #expect(NotificationRows.reveals(photo, under: media))
        #expect(!NotificationRows.reveals(Made(messageID: m, carriesMedia: true, hidingMedia: true), under: media))
        #expect(!NotificationRows.reveals(Made(messageID: m), under: media), "text under Hide Media")
        #expect(NotificationRows.reveals(Made(messageID: m), under: marked))
        #expect(!NotificationRows.reveals(Made(messageID: other), under: marked))
        #expect(!NotificationRows.reveals(Made(messageID: m, hidden: true), under: marked))
        #expect(NotificationRows.reveals(Made(rebuilt: true), under: H(media: false, marks: [], marked: true)))
        #expect(!NotificationRows.reveals(Made(rebuilt: true), under: none))
        // A row that cannot say what it shows: only from a chat that hides something.
        #expect(NotificationRows.reveals(nil, under: media))
        #expect(!NotificationRows.reveals(nil, under: none))
        // A row that shows no message (a reply kept as a draft) never goes for it.
        #expect(!NotificationRows.reveals(Made(), under: H(media: true, marks: [m])))
    }

    /// A sweep takes the rows that reveal, from the chats it judges, and leaves every other row:
    /// another chat's, one with no chat (a generic row) and one that shows nothing hidden.
    @Test func aSweepTakesOnlyTheRowsThatReveal() {
        typealias Made = NotificationRows.Made
        let a = ID16.random(), b = ID16.random(), m = ID16.random()
        let rows = [
            NotificationRows.Shown(identifier: "a-photo", conversation: a, made: Made(messageID: m, carriesMedia: true)),
            NotificationRows.Shown(identifier: "a-text", conversation: a, made: Made(messageID: ID16.random())),
            NotificationRows.Shown(identifier: "a-old", conversation: a, made: nil),
            NotificationRows.Shown(identifier: "b-photo", conversation: b, made: Made(messageID: m, carriesMedia: true)),
            NotificationRows.Shown(identifier: "generic", conversation: nil, made: nil),
            NotificationRows.Shown(identifier: "unknown-chat", conversation: ID16.random(), made: nil),
        ]
        let chats = [a: NotificationRows.Hiding(media: true, marks: []), b: NotificationRows.Hiding(media: false, marks: [])]
        #expect(Set(NotificationRows.revealing(rows, chats: chats)) == ["a-photo", "a-old"])
    }

    /// Codex code round 9: the extension's snapshot is the whole truth, and a chat it leaves out
    /// (past its size limit) shows nothing; a row of such a chat that shows a message goes at the
    /// extension's sweep, while the app's list (maybe still loading) leaves it.
    @Test func aChatTheSnapshotLeavesOutLosesItsMessageRows() {
        typealias Made = NotificationRows.Made
        let known = ID16.random(), left = ID16.random()
        let rows = [
            NotificationRows.Shown(identifier: "left-text", conversation: left, made: Made(messageID: ID16.random())),
            NotificationRows.Shown(identifier: "left-rebuilt", conversation: left, made: Made(rebuilt: true)),
            NotificationRows.Shown(identifier: "left-old", conversation: left, made: nil),
            NotificationRows.Shown(identifier: "left-draft", conversation: left, made: Made()),
            NotificationRows.Shown(identifier: "known-text", conversation: known, made: Made(messageID: ID16.random())),
            NotificationRows.Shown(identifier: "generic", conversation: nil, made: nil),
        ]
        let chats = [known: NotificationRows.Hiding(media: false, marks: [])]
        #expect(Set(NotificationRows.revealing(rows, chats: chats, complete: true)) == ["left-text", "left-rebuilt", "left-old"])
        #expect(NotificationRows.revealing(rows, chats: chats).isEmpty)
    }

    /// What a row was made with goes into its `userInfo` as property-list values and comes back
    /// the same; a row without it, or with a broken one, says nothing (judged as unknown).
    @Test func aRowSaysWhatItWasMadeWith() throws {
        typealias Made = NotificationRows.Made
        for made in [Made(messageID: ID16.random(), sender: ID16.random()), Made(messageID: ID16.random(), carriesMedia: true, hidingMedia: true, hidden: true), Made(rebuilt: true), Made()] {
            let info: [AnyHashable: Any] = [Made.key: made.userInfo]
            #expect(PropertyListSerialization.propertyList(made.userInfo, isValidFor: .binary))
            #expect(Made(userInfo: info) == made)
        }
        #expect(Made(userInfo: [:]) == nil)
        #expect(Made(userInfo: [Made.key: ["c": true]]) == nil)
        #expect(Made(userInfo: [Made.key: ["c": true, "hm": false, "hd": false, "rb": false, "m": "not an id"]]) == nil)
    }

    /// The snapshot's flag alone (no ids) still counts as hiding: a rebuilt or unknown row goes.
    @Test func aSnapshotChatThatOnlySaysItHasHiddenMessagesHides() {
        let chat = TrustSnapshot.Conversation(
            id: ID16.random(), kind: .dm, name: nil, avatar: nil, membershipVersion: 1,
            membershipHash: Bytes32(Data(repeating: 0, count: 32))!, members: [], state: .accepted, mutedUntil: nil,
            hasHidden: true
        )
        let hiding = NotificationRows.Hiding(chat)
        #expect(hiding.any && hiding.marks.isEmpty)
        #expect(NotificationRows.reveals(NotificationRows.Made(rebuilt: true), under: hiding))
    }

    /// The list carries each chat's marks, so a synced mark is seen where rows are cleared.
    @Test func theListCarriesAChatsMarks() async throws {
        let pair = try await Pair.make()
        let c = pair.conversation
        let secret = await pair.ana.send("the secret", in: c)
        try await eventually("ben has it") { await pair.ben.texts(in: c) == ["the secret"] }
        await pair.ben.engine.setHidden(true, messageID: secret, conversationID: c)
        try await eventually("listed") {
            await pair.ben.probe.conversations.first { $0.id == c }?.hiddenMessageIDs.map { $0.lowercased() } == [secret.lowercased()]
        }
        await pair.stop()
    }

    @Test func aRequestRowGoesOnlyOnceItsRequestIsAnswered() {
        let ana = ID16.random().uuidString, ben = ID16.random().uuidString
        let asking: Set = [ana.lowercased()]
        #expect(!NotificationRows.requestAnswered(requester: ana, asking: asking))
        #expect(NotificationRows.requestAnswered(requester: ben, asking: asking))
        // A row that names nobody stays while any request waits.
        #expect(!NotificationRows.requestAnswered(requester: nil, asking: asking))
        #expect(NotificationRows.requestAnswered(requester: nil, asking: []))
    }

    @Test func readRemovesOnlyRowsAtOrBelowTheReadSeq() {
        let rows = [
            DeliveredRow(identifier: "m.a", thread: "a", seq: 10), DeliveredRow(identifier: "p.a", thread: "a", seq: 12),
            DeliveredRow(identifier: "m.b", thread: "b", seq: 3), DeliveredRow(identifier: "x", thread: "a", seq: nil),
        ]
        #expect(NotificationRows.read(rows, thread: "a", through: 10) == ["m.a"])
        #expect(NotificationRows.read(rows, thread: "a", through: 12) == ["m.a", "p.a"])
        #expect(NotificationRows.read(rows, thread: "c", through: 99).isEmpty)
        #expect(NotificationRows.showing(rows, thread: "a", seq: 12) == ["p.a"])
    }

    // MARK: Registration

    @Test func pushSecretIsMadeOnceAndEnvironmentFollowsTheProfile() throws {
        let secrets = InMemorySecretStore(process: .app)
        let first = try PushSecret.ensure(in: secrets)
        let second = try PushSecret.ensure(in: secrets)
        #expect(first.count == 32 && second == first)

        func profile(_ environment: String?) -> Data {
            let aps = environment.map { "<key>aps-environment</key><string>\($0)</string>" } ?? ""
            let plist = #"<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>Entitlements</key><dict>"# + aps + "</dict></dict></plist>"
            return Data([0x30, 0x82, 0x01]) + Data(plist.utf8) + Data([0xA0, 0x82])
        }
        #expect(PushEnvironment.isSandbox(profile: profile("development")) == true)
        #expect(PushEnvironment.isSandbox(profile: profile("production")) == false)
        #expect(PushEnvironment.isSandbox(profile: profile(nil)) == nil)
        #expect(PushEnvironment.isSandbox(profile: Data("junk".utf8)) == nil)
        #expect(MessagesSharedEnvironment.appKeychainGroup(shared: "TEAM123456.com.example.plain.shared", bundlePrefix: "com.example.plain") == "TEAM123456.com.example.plain")
    }

    // MARK: The Share extension

    @Test func shareTargetsFailClosedAndSearch() throws {
        let w = try World()
        let session = try #require(MessagesSessionFile.read(w.files.session))
        let snapshot = try #require(w.files.snapshot(secrets: w.secrets.view(as: .appExtension), session: session))
        let targets = ShareTargets.all(snapshot)
        #expect(targets.map(\.title) == ["Ana", "Trip"] && targets[0].detail == "@ana" && targets[1].detail == "3 people")
        #expect(ShareTargets.search(targets, "@AN").map(\.title) == ["Ana", "Trip"])
        #expect(ShareTargets.search(targets, "trip").map(\.title) == ["Trip"])
        #expect(ShareTargets.search(targets, "ben").map(\.title) == ["Trip"])
        #expect(ShareTargets.search(targets, " ").count == 2 && ShareTargets.search(targets, "zed").isEmpty)
        // The grid's pictures: a DM is its person, a group its first two others, by account (their wash).
        #expect(targets[0].faces == [ShareFace(account: w.ana.id, name: "Ana", avatar: nil)])
        #expect(targets[1].faces.map(\.account) == [w.ana.id, w.ben.id] && targets[1].faces.map(\.initial) == ["A", "B"])
        // A group is found by its people's names too, and a search ignores accents.
        var lucia = targets[0]
        lucia.title = "Lucía"
        #expect(ShareTargets.search([ShareTarget(id: lucia.id, title: "Lucía", detail: "@lu", avatar: nil, isGroup: false)], "LUCIA").count == 1)
        #expect(ShareTargets.sendTitle([]) == "Send" && ShareTargets.sendTitle([targets[0]]) == "Send to Ana" && ShareTargets.sendTitle(targets) == "Send to 2")
        // A group by its whole name: its first word alone names something else.
        var group = targets[1]
        group.title = "Trip to Lisbon"
        #expect(ShareTargets.sendTitle([group]) == "Send to Trip to Lisbon")

        let blocked = try World(anaBlocked: true)
        let blockedSession = try #require(MessagesSessionFile.read(blocked.files.session))
        let s2 = try #require(blocked.files.snapshot(secrets: blocked.secrets, session: blockedSession))
        #expect(ShareTargets.all(s2).map(\.title) == ["Trip"])
    }

    @Test func handoffRecordsArePublishedWholeAndImportedOnce() async throws {
        let w = try World()
        let store = HandoffStore(files: w.files)
        // The sharing app's preview picture travels beside the record, never in its JSON.
        let content = HandoffRecord.Content(url: URL(string: "https://example.com/a?b=1"), title: "A page", text: "look", picture: Data([0xFF, 0xD8, 0xFF]))
        let record = HandoffRecord(
            clientID: Identifiers.makeClientID(nowMs: Self.now), generation: 3, accountID: w.me.id, deviceID: w.me.device,
            conversationID: w.dm, content: content, createdAt: Self.now
        )
        #expect(!String(decoding: record.json, as: UTF8.self).contains("picture"))
        try store.publish(record)
        try store.publish(HandoffRecord(
            clientID: .random(), generation: 2, accountID: w.me.id, deviceID: w.me.device,
            conversationID: w.dm, content: content, createdAt: Self.now
        ))
        // A shipped build's Save for Later record (signed out): the app's share-saves import owns it.
        let saved = store.directory.appending(path: "saved-1", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: saved, withIntermediateDirectories: true)
        try Data(#"{"created_at":1,"url":"https://example.com/a","v":1}"#.utf8).write(to: saved.appending(path: "record.json"))
        #expect(store.waitingCount == 2)
        // Nothing temporary is left behind.
        #expect(try FileManager.default.contentsOfDirectory(atPath: store.directory.path).allSatisfy { !$0.hasPrefix(".tmp-") })

        // A record another process holds is left alone.
        let held = try #require(HandoffStore.Lock(store.directory.appending(path: record.clientID.uuidString).appending(path: "lock")))
        let seen = Seen()
        #expect(await store.importAll(generation: 3, accountID: w.me.id, deviceID: w.me.device, nowMs: Self.now) { await seen.add($0); return true } == 0)
        held.release()
        // (The other generation's record was deleted unread in that pass.)
        #expect(store.waitingCount == 1)

        // A commit that fails keeps the record; the next pass imports it, once.
        #expect(await store.importAll(generation: 3, accountID: w.me.id, deviceID: w.me.device, nowMs: Self.now) { _ in false } == 0)
        #expect(await store.importAll(generation: 3, accountID: w.me.id, deviceID: w.me.device, nowMs: Self.now) { await seen.add($0); return true } == 1)
        #expect(await store.importAll(generation: 3, accountID: w.me.id, deviceID: w.me.device, nowMs: Self.now) { await seen.add($0); return true } == 0)
        #expect(await seen.records == [record] && store.waitingCount == 0)

        // A record over 30 days old is dropped, not sent.
        try store.publish(HandoffRecord(
            clientID: .random(), generation: 3, accountID: w.me.id, deviceID: w.me.device,
            conversationID: w.dm, content: content, createdAt: Self.now
        ))
        #expect(await store.importAll(generation: 3, accountID: w.me.id, deviceID: w.me.device, nowMs: Self.now + 31 * MessagesRules.dayMs) { await seen.add($0); return true } == 0)
        #expect(store.waitingCount == 0)
        // The Save for Later record is never this import's, however old: the reading list takes it.
        #expect(FileManager.default.fileExists(atPath: saved.appending(path: "record.json").path))
    }

    /// C7 (design §13 [r25]): records whose account or device differs at the same generation
    /// (or carrying explicit JSON null / malformed provenance) are rejected and deleted immediately;
    /// pre-update legacy records omitting both `account_id` and `device_id` are never imported and
    /// stay on disk until normal expiry removes them.
    @Test(.timeLimit(.minutes(2)))
    func handoffImportRejectsUnknownOrMismatchedProvenance() async throws {
        let w = try World()
        let store = HandoffStore(files: w.files)
        let legacyID = Identifiers.makeClientID(nowMs: Self.now)
        let legacyJSON = Data(
            #"{"client_id":"\#(legacyID.uuidString)","conversation_id":"\#(w.dm.uuidString)","created_at":\#(Self.now),"generation":3,"text":"old","v":1}"#.utf8
        )
        let parsedLegacy = try #require(HandoffRecord.parse(legacyJSON))
        #expect(parsedLegacy.accountID == nil && parsedLegacy.deviceID == nil && parsedLegacy.isLegacy && parsedLegacy.generation == 3)

        let nullProvID = Identifiers.makeClientID(nowMs: Self.now)
        let nullProvJSON = Data(
            #"{"account_id":null,"client_id":"\#(nullProvID.uuidString)","conversation_id":"\#(w.dm.uuidString)","created_at":\#(Self.now),"device_id":null,"generation":3,"text":"null-prov","v":1}"#.utf8
        )
        #expect(HandoffRecord.parse(nullProvJSON) == nil)
        let nullProvDir = store.directory.appending(path: nullProvID.uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: nullProvDir, withIntermediateDirectories: true)
        try nullProvJSON.write(to: nullProvDir.appending(path: HandoffStore.recordName))
        try Data().write(to: nullProvDir.appending(path: HandoffStore.lockName))

        let legacyDir = store.directory.appending(path: legacyID.uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: legacyDir, withIntermediateDirectories: true)
        try legacyJSON.write(to: legacyDir.appending(path: HandoffStore.recordName))
        try Data().write(to: legacyDir.appending(path: HandoffStore.lockName))

        let content = HandoffRecord.Content(url: nil, text: "foreign")
        try store.publish(HandoffRecord(
            clientID: .random(), generation: 3, accountID: w.ana.id, deviceID: w.me.device,
            conversationID: w.dm, content: content, createdAt: Self.now
        ))
        try store.publish(HandoffRecord(
            clientID: .random(), generation: 3, accountID: w.me.id, deviceID: w.ana.device,
            conversationID: w.dm, content: content, createdAt: Self.now
        ))
        #expect(store.waitingCount == 4)

        let accountID = w.me.id
        let deviceID = w.me.device
        let seen = Seen()
        let imported = try await within("import rejects missing and mismatched provenance") {
            await store.importAll(generation: 3, accountID: accountID, deviceID: deviceID, nowMs: Self.now) {
                await seen.add($0)
                return true
            }
        }
        #expect(imported == 0)
        #expect(await seen.records.isEmpty)
        // Known-provenance mismatches and explicit-null provenance are deleted immediately; the legacy record stays until expiry.
        #expect(store.waitingCount == 1)
        #expect(FileManager.default.fileExists(atPath: legacyDir.path))
        #expect(!FileManager.default.fileExists(atPath: nullProvDir.path))

        // Past the 30-day record life, expiry removes the unimported legacy record.
        let expiredImport = try await within("expired legacy record removed at expiry") {
            await store.importAll(generation: 3, accountID: accountID, deviceID: deviceID, nowMs: Self.now + 31 * MessagesRules.dayMs) {
                await seen.add($0)
                return true
            }
        }
        #expect(expiredImport == 0)
        #expect(await seen.records.isEmpty)
        #expect(store.waitingCount == 0)
    }

    @Test func shareSessionWritesOneRecordPerRecipientAndStopsWhenSignedOut() async throws {
        let w = try World()
        let environment = MessagesSharedEnvironment(
            keychain: KeychainConfiguration(bundlePrefix: "com.example.plain", appGroup: "T.app", sharedGroup: "T.shared"),
            files: w.files, api: URL(string: "https://example.com")!, bundlePrefix: "com.example.plain"
        )
        let session = ShareSession(environment: environment, secrets: w.secrets.view(as: .appExtension))
        guard case .ready(let targets) = session.state() else {
            Issue.record("expected targets")
            return
        }
        let all = await session.write(.init(url: URL(string: "https://example.com"), text: nil), to: targets)
        #expect(all == ShareResult(sent: targets, failed: []))
        #expect(HandoffStore(files: w.files).waitingCount == 2)

        // Another sign-in while the sheet is open: picks made under the old session are refused.
        try MessagesSessionFile(signedIn: true, generation: 5, accountID: w.ana.id, deviceID: w.ana.device).write(to: w.files.session)
        #expect(await session.write(.init(url: nil, text: "x"), to: targets).isSignedOut)
        #expect(HandoffStore(files: w.files).waitingCount == 2)

        try MessagesSessionFile(signedIn: false, generation: 6, accountID: nil, deviceID: nil).write(to: w.files.session)
        #expect(session.state() == .signedOut)
        #expect(await session.write(.init(url: nil, text: "x"), to: targets).isSignedOut)
        #expect(HandoffStore(files: w.files).waitingCount == 2)
    }
}

extension NotificationsTests {
    private func shareSession(_ w: World) -> ShareSession {
        let environment = MessagesSharedEnvironment(
            keychain: KeychainConfiguration(bundlePrefix: "com.example.plain", appGroup: "T.app", sharedGroup: "T.shared"),
            files: w.files, api: URL(string: "https://example.com")!, bundlePrefix: "com.example.plain"
        )
        return ShareSession(environment: environment, secrets: w.secrets.view(as: .appExtension))
    }

    private func targets(_ session: ShareSession) throws -> [ShareTarget] {
        guard case .ready(let targets) = session.state() else { throw CancellationError() }
        return targets
    }

    @Test func aChatThatLeftTheSnapshotIsGoneAndTheOthersStillSend() async throws {
        let w = try World()
        let session = shareSession(w)
        let targets = try targets(session)
        try w.drop(w.dm)
        let result = await session.write(.init(url: URL(string: "https://example.com"), text: nil), to: targets)
        #expect(result.sent.map(\.id) == [w.group])
        #expect(result.failed == [.init(target: targets[0], reason: .conversationGone)])
        #expect(!result.isSignedOut)
        #expect(HandoffStore(files: w.files).waitingCount == 1)
        #expect(ShareTargets.outcome(result) == "Couldn't send to Ana: that chat is gone.\nSent to Trip.")
    }

    @Test func aSignOutBetweenTwoWritesStopsThePicksNotYetWritten() async throws {
        let w = try World()
        let session = shareSession(w)
        let targets = try targets(session)
        let store = HandoffStore(files: w.files)
        let result = await session.send(.init(url: nil, text: "x"), to: targets, open: { record in
            let open = try store.open(record)
            try MessagesSessionFile(signedIn: false, generation: 4, accountID: nil, deviceID: nil).write(to: w.files.session)
            return open
        }, deliver: Self.accepted)
        #expect(result.sent == [targets[0]] && result.failed == [.init(target: targets[1], reason: .signedOut)])
        #expect(!result.isSignedOut && store.waitingCount == 1)
        #expect(ShareTargets.outcome(result)
            == "Couldn't send to Trip: Messages signed out. Open Plain to sign in.\nSent to Ana.")
    }

    @Test func aPickThatCannotBeWrittenFailsAloneAndWhole() async throws {
        let w = try World()
        let session = shareSession(w)
        let targets = try targets(session)
        let store = HandoffStore(files: w.files)
        // The second write fails: the first pick is kept, the second is named.
        var writes = 0
        let result = await session.send(.init(url: nil, text: "x"), to: targets, open: { record in
            writes += 1
            if writes == 2 { throw HandoffStore.Failure.io(ENOSPC) }
            return try store.open(record)
        }, deliver: Self.accepted)
        #expect(result.sent == [targets[0]] && result.failed == [.init(target: targets[1], reason: .notSaved)])
        #expect(store.waitingCount == 1)
        #expect(ShareTargets.outcome(result)
            == "Couldn't send to Trip. Free up space, then try again.\nSent to Ana.")

        // A folder that takes no writes: every pick fails whole, nothing half-written is left.
        let fm = FileManager.default
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: store.directory.path)
        let none = await session.write(.init(url: nil, text: "y"), to: targets)
        #expect(none.sent.isEmpty && none.failed.map(\.reason) == [.notSaved, .notSaved])
        #expect(try fm.contentsOfDirectory(atPath: store.directory.path).count == 1)
        #expect(ShareTargets.outcome(none) == "Couldn't send to Ana and Trip. Free up space, then try again.")
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: store.directory.path)
    }

    @Test func snapshotCacheReusesUnchangedFileAndFailsClosedOnChange() throws {
        let w = try World()
        let session = try #require(MessagesSessionFile.read(w.files.session))

        final class CountingSecrets: SecretStore, @unchecked Sendable {
            private let inner: any SecretStore
            private let lock = NSLock()
            var snapshotKeyReads = 0
            init(_ inner: any SecretStore) { self.inner = inner }
            func read(_ item: SecretItem) throws -> Data? {
                if case .snapshotKey = item { lock.withLock { snapshotKeyReads += 1 } }
                return try inner.read(item)
            }
            func write(_ item: SecretItem, _ value: Data) throws { try inner.write(item, value) }
            func delete(_ item: SecretItem) throws { try inner.delete(item) }
            func prekeyIDs() throws -> [ID16] { try inner.prekeyIDs() }
            func syncedAccountKeyIDs(_ account: ID16) throws -> [Bytes32] { try inner.syncedAccountKeyIDs(account) }
            func localAccountKeyAccounts() throws -> [ID16] { try inner.localAccountKeyAccounts() }
            func keptAccountKeyIDs(_ account: ID16) throws -> [Bytes32] { try inner.keptAccountKeyIDs(account) }
            func resetProofNames() throws -> [ResetProofName] { try inner.resetProofNames() }
            func signOutTokenIDs() throws -> [ID16] { try inner.signOutTokenIDs() }
            func deleteDeviceItems() throws { try inner.deleteDeviceItems() }
        }

        let counted = CountingSecrets(w.secrets)
        let perPush = SnapshotCache(reuseKeyWithinInstance: true)
        let first = try #require(w.files.snapshot(secrets: counted, session: session, cache: perPush))
        let second = try #require(w.files.snapshot(secrets: counted, session: session, cache: perPush))
        #expect(first.generation == second.generation)
        // Per-push cache skips repeat `.snapshotKey` reads when stat and session are unchanged.
        #expect(counted.snapshotKeyReads == 1)

        // Replacing trust.snapshot (new inode/mtime via DurableFile.publish) immediately misses and reloads.
        try w.change(w.dm) { $0.hidesMedia = true }
        let updated = try #require(w.files.snapshot(secrets: counted, session: session, cache: perPush))
        #expect(updated.conversation(w.dm)?.hidesMedia == true)
        #expect(updated.generation == first.generation + 1)
        #expect(counted.snapshotKeyReads == 2)

        // Removing trust.snapshot fails closed immediately even on the warm per-push cache.
        try FileManager.default.removeItem(at: w.files.trustSnapshot)
        #expect(w.files.snapshot(secrets: counted, session: session, cache: perPush) == nil)
    }
}

extension NotificationsTests {
    /// The server took it: these tests are about the records, not the send (`ShareSendTests`).
    static let accepted: @Sendable (OpenHandoff, MessagesSessionFile) async -> Result<HandoffRecord.Sent, ShareFailure> = { _, _ in
        .success(.init(seq: 1, acceptedAt: 1))
    }
}

extension ShareSession {
    /// `send` with the real records and a server that takes everything.
    func write(_ content: HandoffRecord.Content, to targets: [ShareTarget]) async -> ShareResult {
        let store = HandoffStore(files: environment.files)
        return await send(content, to: targets, open: { try store.open($0) }, deliver: NotificationsTests.accepted)
    }
}

private actor Seen {
    var records: [HandoffRecord] = []
    func add(_ r: HandoffRecord) { records.append(r) }
}
