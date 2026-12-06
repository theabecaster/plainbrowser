import Foundation
@testable import MessagesCore
import Testing

/// Milestone 4: the trust snapshot for extensions and the NSE's reduced opening (protocol §8, §14).
@Suite struct SnapshotTests {
    let now: UInt64 = 1_796_342_400_000
    let key = Crypto.random32(), pushSecret = Crypto.random32()

    struct World {
        var me = TestAccount(1), ana = TestAccount(2), cat = TestAccount(3)
        let prekey = PrekeyPrivate()
        let conversation = id(0xC0)
        let hash = Crypto.sha256(Data("commit".utf8))
        var myDevice: ID16 { me.firstDevice }

        func snapshot(now: UInt64) throws -> TrustSnapshot {
            TrustSnapshot(
                generation: 7, generatedAt: now, accountID: me.id, deviceID: me.firstDevice, selfHandle: "me",
                contacts: [
                    .init(try ContactTrust(firstContact: ana.head), handle: "ana", name: "Ana", avatar: nil, blocked: false),
                    .init(try ContactTrust(firstContact: cat.head), handle: "cat", name: "Cat \"C\"\n", avatar: String(repeating: "ab", count: 32), blocked: false),
                ],
                conversations: [
                    .init(id: conversation, kind: .group, name: "Trip", avatar: nil, membershipVersion: 2, membershipHash: hash,
                          members: [Member(account: me.id, role: .admin), Member(account: ana.id, role: .member), Member(account: cat.id, role: .member)],
                          state: .accepted, mutedUntil: now + 5),
                    .init(id: id(0xC2), kind: .dm, name: nil, avatar: nil, membershipVersion: 1, membershipHash: hash,
                          members: [Member(account: me.id, role: .admin), Member(account: ana.id, role: .admin)], state: .request, mutedUntil: nil),
                ],
                selfList: me.head
            )
        }

        func seal(
            _ json: String, from sender: TestAccount, at ts: UInt64, class c: EnvelopeClass = .message, notify: Notify = .normal,
            conversation: ID16? = nil, version: UInt64 = 2, key: DeviceKey? = nil
        ) throws -> SealedEnvelope {
            let body = Data(json.utf8)
            let client = Identifiers.makeClientID(nowMs: ts)
            let h = EnvelopeHeader(
                envelopeClass: c, notify: notify, conversationID: conversation ?? self.conversation, membershipVersion: version,
                membershipHash: hash, senderAccount: sender.id, senderDevice: sender.firstDevice, recipientAccount: me.id,
                recipientDevice: me.firstDevice, prekeyID: prekey.prekeyID, clientID: client, senderTs: ts, reply: nil,
                bodyLen: UInt32(body.count), bodyHash: Crypto.sha256(body)
            )
            return try Envelope.seal(header: h, body: body, deviceKey: key ?? sender.devices[sender.firstDevice]!, recipientPrekey: prekey.publicKey)
        }
    }

    @Test func snapshotRoundTripsAndFailsClosed() throws {
        let w = World()
        let snapshot = try w.snapshot(now: now)
        let file = try #require(snapshot.file(key: key))
        #expect(TrustSnapshot.read(file: file, key: key, account: w.me.id, device: w.myDevice) == snapshot)
        // The MAC is the vector's construction over the JSON bytes.
        #expect(Data(file.prefix(32)) == TrustSnapshotFile.mac(key: key, json: Data(file.dropFirst(32))).raw)
        // Another key, one changed byte, another account or device, a truncated file: unreadable.
        #expect(TrustSnapshot.read(file: file, key: Crypto.random32(), account: w.me.id, device: w.myDevice) == nil)
        var flipped = file
        flipped[file.count - 5] ^= 1
        #expect(TrustSnapshot.read(file: flipped, key: key, account: w.me.id, device: w.myDevice) == nil)
        #expect(TrustSnapshot.read(file: file, key: key, account: w.ana.id, device: w.myDevice) == nil)
        #expect(TrustSnapshot.read(file: file, key: key, account: w.me.id, device: id(9)) == nil)
        #expect(TrustSnapshot.read(file: Data(file.prefix(40)), key: key, account: w.me.id, device: w.myDevice) == nil)
        #expect(TrustSnapshot.read(file: Data(), key: key, account: w.me.id, device: w.myDevice) == nil)

        // A correctly MACed file with an unknown `v`, a missing member or a wrong type is unreadable whole.
        func remac(_ edit: (String) -> String) -> Data {
            let json = Data(edit(String(decoding: file.dropFirst(32), as: UTF8.self)).utf8)
            return TrustSnapshotFile.mac(key: key, json: json).raw + json
        }
        #expect(TrustSnapshot.read(file: remac { $0 }, key: key, account: w.me.id, device: w.myDevice) == snapshot)
        for edit: (String) -> String in [
            { $0.replacingOccurrences(of: #""v":1"#, with: #""v":2"#) },
            { $0.replacingOccurrences(of: #""self_handle":"me","#, with: "") },
            { $0.replacingOccurrences(of: #""blocked":false"#, with: #""blocked":0"#) },
            { $0.replacingOccurrences(of: #""key_state":"tofu""#, with: #""key_state":"trusted""#) },
            { $0.replacingOccurrences(of: #""list_version":1"#, with: #""list_version":2"#) },
            { $0.replacingOccurrences(of: #""generation":7"#, with: #""generation":7.5"#) },
            { $0.replacingOccurrences(of: #""generation":7"#, with: #""generation":7,"generation":8"#) },
        ] {
            #expect(TrustSnapshot.read(file: remac(edit), key: key, account: w.me.id, device: w.myDevice) == nil)
        }
        // Unknown members are ignored.
        #expect(TrustSnapshot.read(file: remac { $0.replacingOccurrences(of: #""v":1"#, with: #""v":1,"future":[1]"#) }, key: key, account: w.me.id, device: w.myDevice) == snapshot)

        // Past the size limit the least recently active conversations are left out.
        let small = try #require(snapshot.file(key: key, maxBytes: file.count - 10))
        let read = try #require(TrustSnapshot.read(file: small, key: key, account: w.me.id, device: w.myDevice))
        #expect(read.conversations.map(\.id) == [w.conversation] && read.contacts == snapshot.contacts)
        #expect(snapshot.file(key: key, maxBytes: 100) == nil)

        // Avatars are named by their hash.
        let avatar = Data("jpeg".utf8)
        #expect(TrustSnapshot.isValidAvatar(name: TrustSnapshot.avatarFileName(avatar), bytes: avatar))
        #expect(!TrustSnapshot.isValidAvatar(name: TrustSnapshot.avatarFileName(avatar), bytes: Data("other".utf8)))
        #expect(!TrustSnapshot.isValidAvatar(name: TrustSnapshot.avatarFileName(Data(count: 65537)), bytes: Data(count: 65537)))
    }

    @Test func nseShowsContentOnlyWhenEveryStepPasses() throws {
        let w = World()
        var snapshot = try w.snapshot(now: now)
        let ref = PushRef.ref(pushSecret: pushSecret, conversation: w.conversation)
        let text = #"{"t":"text","text":"hola @me","mentions":[""# + w.me.id.uuidString + #""]}"#
        func open(
            _ sealed: SealedEnvelope, kind: NSEOpening.PushKind = .messages, ref r: String? = nil, prekey: PrekeyPrivate? = nil,
            snapshot s: TrustSnapshot? = nil, at: UInt64? = nil
        ) -> NSEOutcome {
            NSEOpening.open(sealed, kind: kind, ref: r ?? ref, rs: 41, prekey: prekey ?? w.prekey, snapshot: s ?? snapshot, pushSecret: pushSecret, nowMs: at ?? now)
        }
        let good = try w.seal(text, from: w.ana, at: now, notify: .ping)
        guard case .show(let shown) = open(good, kind: .mentions) else { Issue.record("not shown"); return }
        #expect(shown.notify == .ping && shown.header.senderAccount == w.ana.id)
        #expect(NSEOpening.conversation(forRef: ref, snapshot: snapshot, pushSecret: pushSecret) == w.conversation)
        #expect(NSEOpening.conversation(forRef: "nope", snapshot: snapshot, pushSecret: pushSecret) == nil)
        // A forged `ping` without the handle in the text is shown as normal.
        guard case .show(let lowered) = open(try w.seal(#"{"t":"text","text":"hola","mentions":[""# + w.me.id.uuidString + #""]}"#, from: w.ana, at: now, notify: .ping))
        else { Issue.record("not shown"); return }
        #expect(lowered.notify == .normal)

        // Each failing step shows the generic row.
        #expect(open(good, prekey: PrekeyPrivate()) == .generic)  // 1
        #expect(NSEOpening.open(good, kind: .messages, ref: ref, rs: 41, prekey: nil, snapshot: snapshot, pushSecret: pushSecret, nowMs: now) == .generic)
        #expect(open(try w.seal(text, from: TestAccount(9), at: now)) == .generic)  // 3: not a contact
        #expect(open(try w.seal(text, from: w.ana, at: now, key: DeviceKey())) == .generic)  // 3: signature
        var blocked = snapshot
        blocked.contacts[0].blocked = true
        #expect(open(good, snapshot: blocked) == .generic)
        var changed = snapshot
        changed.contacts[0].keyState = .changed
        #expect(open(good, snapshot: changed) == .generic)
        #expect(open(try w.seal(text, from: w.ana, at: now + 600_001)) == .generic)  // 4
        #expect(open(try w.seal(text, from: w.ana, at: now, version: 3)) == .generic)  // 5: another version
        #expect(open(try w.seal(text, from: w.ana, at: now, conversation: id(0xC2), version: 1)) == .generic)  // 5: a request
        #expect(open(try w.seal(text, from: w.ana, at: now, conversation: id(0xC9))) == .generic)  // 5: unknown
        var notMember = snapshot
        notMember.conversations[0].members.removeAll { $0.account == w.ana.id }
        #expect(open(good, snapshot: notMember) == .generic)
        #expect(open(good, ref: "AAAAAAAAAAAAAAAAAAAAAA") == .generic)  // 6
        #expect(open(good, at: now + 7 * 86_400_000) != .generic && open(good, at: now + 7 * 86_400_000 + 1) == .generic)  // 7
        #expect(open(try w.seal(#"{"t":"receipt","state":"read","targets":["01a23e59-d788-77ed-85e7-19a7d552df44"]}"#, from: w.ana, at: now, class: .control, notify: .none)) == .generic)  // 8
        #expect(open(try w.seal(#"{"t":"text","text":"x"}"#, from: w.ana, at: now, class: .control, notify: .none)) == .generic)  // the matrix
        // A device the snapshot lists as removed is not trusted.
        snapshot.contacts[0].removed = [w.ana.firstDevice]
        #expect(open(good) == .generic)
    }

    /// State test "an NSE unsend rebuild with a `previous` from another sender (removed, not
    /// rebuilt)" (protocol §15).
    @Test func nseUnsendRebuildsOnlyFromTheUnsendersOwnWords() throws {
        let w = World()
        let snapshot = try w.snapshot(now: now)
        let ref = PushRef.ref(pushSecret: pushSecret, conversation: w.conversation)
        let target = "01a23e59-d788-77ed-85e7-19a7d552df44"
        func unsend(previous: String) throws -> NSEOutcome {
            let json = #"{"t":"unsend","target":""# + target + #"","target_seq":44"# + previous + "}"
            return NSEOpening.open(
                try w.seal(json, from: w.ana, at: now, class: .control, notify: .retract), kind: .unsend, ref: ref, rs: 41,
                prekey: w.prekey, snapshot: snapshot, pushSecret: pushSecret, nowMs: now
            )
        }
        func previous(sender: ID16, seq: UInt64) -> String {
            #","previous":{"seq":"# + String(seq) + #","sender":""# + sender.uuidString + #"","text":"before"}"#
        }
        let t = ID16(uuidString: target)!
        guard case .unsend(let conversation, let named, 44, let rebuilt) = try unsend(previous: previous(sender: w.ana.id, seq: 43)) else {
            Issue.record("no unsend"); return
        }
        #expect(conversation == w.conversation && named == t && rebuilt?.text == "before")
        // Another sender's words, a previous at or below the read position, or none: removed, not rebuilt.
        #expect(try unsend(previous: previous(sender: w.cat.id, seq: 43)) == .unsend(conversation: w.conversation, target: t, targetSeq: 44, rebuild: nil))
        #expect(try unsend(previous: previous(sender: w.ana.id, seq: 41)) == .unsend(conversation: w.conversation, target: t, targetSeq: 44, rebuild: nil))
        #expect(try unsend(previous: "") == .unsend(conversation: w.conversation, target: t, targetSeq: 44, rebuild: nil))
        // An unsend push that fails a step changes nothing; a message push that carries an unsend is generic.
        let sealed = try w.seal(#"{"t":"unsend","target":""# + target + #"","target_seq":44}"#, from: w.ana, at: now, class: .control, notify: .retract)
        #expect(NSEOpening.open(sealed, kind: .unsend, ref: "x", rs: 41, prekey: w.prekey, snapshot: snapshot, pushSecret: pushSecret, nowMs: now) == .nothing)
        #expect(NSEOpening.open(sealed, kind: .messages, ref: ref, rs: 41, prekey: w.prekey, snapshot: snapshot, pushSecret: pushSecret, nowMs: now) == .generic)
        let quiet = try w.seal(#"{"t":"unsend","target":""# + target + #"","target_seq":44}"#, from: w.ana, at: now, class: .control, notify: .none)
        #expect(NSEOpening.open(quiet, kind: .unsend, ref: ref, rs: 41, prekey: w.prekey, snapshot: snapshot, pushSecret: pushSecret, nowMs: now) == .nothing)
    }
}

/// Review round fixes for the wire models and the NSE.
@Suite struct WireReviewTests {
    @Test func pushMembersFitTheirKind() throws {
        let aps = #""aps":{"alert":{"loc-key":"NEW_MESSAGE"},"badge":1,"category":"msg","interruption-level":"active","mutable-content":1,"target-content-id":"r","thread-id":"r""#
        func decode(_ p: String, aps a: String? = nil) -> Wire.PushPayload? { try? Wire.decode(Wire.PushPayload.self, from: Data(("{" + (a ?? aps + "}") + #","p":"# + p + "}").utf8)) }
        #expect(decode(#"{"k":"m","r":"x","s":1,"rs":0,"n":1,"w":0,"f":3}"#) != nil)
        #expect(decode(#"{"k":"m","r":"x","s":1,"rs":0}"#) == nil)
        #expect(decode(#"{"k":"m","r":"x","s":1,"rs":0,"n":1,"w":0}"#) == nil)
        #expect(decode(#"{"k":"m","r":"x","s":1,"rs":0,"n":1,"w":0,"f":3,"e":"AAAA"}"#) == nil)
        #expect(decode(#"{"k":"x","r":"x","s":1,"rs":0,"f":3}"#) != nil && decode(#"{"k":"x","r":"x","s":1,"rs":0}"#) == nil)
        #expect(decode(#"{"k":"c","r":"x","s":1,"rs":0}"#) != nil && decode(#"{"k":"c","r":"x","s":1,"rs":0,"f":3}"#) == nil)
        // The badge is required; the only fraction is aps.relevance-score, in 0 to 1.
        let p = #"{"k":"c","r":"x","s":1,"rs":0}"#
        #expect(decode(p, aps: aps.replacingOccurrences(of: #""badge":1,"#, with: "") + "}") == nil)
        #expect(decode(p, aps: aps + #","relevance-score":0.8}"#) != nil)
        #expect(decode(p, aps: aps + #","relevance-score":1}"#) != nil && decode(p, aps: aps + #","relevance-score":2}"#) == nil)
        #expect(decode(p, aps: aps + #","relevance-score":1.5}"#) == nil && decode(p, aps: aps + #","relevance-score":-1}"#) == nil)
        #expect(decode(#"{"k":"c","r":"x","s":1,"rs":0,"relevance-score":0.5}"#) == nil)
    }

    @Test func eventStreamIsBoundedAndTakesBareCR() {
        var cr = Wire.EventStreamParser()
        let events = cr.feed(Array("event: revoked\rdata: {}\r\r".utf8))
        #expect(events.count == 1)
        var mixed = Wire.EventStreamParser()
        // CR and LF split across chunks are one line end.
        #expect(mixed.feed(Array("event: rollover\r".utf8)).isEmpty)
        #expect(mixed.feed(Array("\ndata: {}\r\n\r\n".utf8)).count == 1)
        var long = Wire.EventStreamParser()
        let chunk = [UInt8](repeating: 0x61, count: 1 << 18)
        var out = [Wire.Event]()
        for _ in 0..<6 { out += long.feed(chunk) }
        #expect(long.failed && out.count == 1)
        #expect(long.feed(Array("event: rollover\ndata: {}\n\n".utf8)).isEmpty)
        var data = Wire.EventStreamParser()
        out = []
        let line = Array(("data: " + String(repeating: "a", count: 1 << 17) + "\n").utf8)
        for _ in 0..<10 { out += data.feed(line) }
        #expect(data.failed && out.count == 1)
    }
}

extension SnapshotTests {
    @Test func nseNeverRaisesWhatTheServerChose() throws {
        let w = World()
        let snapshot = try w.snapshot(now: now)
        let ref = PushRef.ref(pushSecret: pushSecret, conversation: w.conversation)
        let text = #"{"t":"text","text":"hola @me","mentions":[""# + w.me.id.uuidString + #""]}"#
        let sealed = try w.seal(text, from: w.ana, at: now, notify: .ping)
        func open(_ kind: NSEOpening.PushKind) -> Notify? {
            guard case .show(let e) = NSEOpening.open(sealed, kind: kind, ref: ref, rs: 41, prekey: w.prekey, snapshot: snapshot, pushSecret: pushSecret, nowMs: now)
            else { return nil }
            return e.notify
        }
        // A valid mention on a Messages row (the server's ping cap lowered it) stays `normal`.
        #expect(open(.mentions) == .ping && open(.messages) == .normal)
        // A text padded to the resend-only bucket is never shown.
        let body = Data(#"{"t":"text","text":"x"}"#.utf8)
        let client = Identifiers.makeClientID(nowMs: now)
        let h = EnvelopeHeader(
            envelopeClass: .message, notify: .normal, conversationID: w.conversation, membershipVersion: 2, membershipHash: w.hash,
            senderAccount: w.ana.id, senderDevice: w.ana.firstDevice, recipientAccount: w.me.id, recipientDevice: w.myDevice,
            prekeyID: w.prekey.prekeyID, clientID: client, senderTs: now, reply: nil, bodyLen: UInt32(body.count), bodyHash: Crypto.sha256(body)
        ).encoded()
        let sig = try w.ana.devices[w.ana.firstDevice]!.signing.sign(Envelope.signedBytes(header: h))
        var p = h + body + sig
        p.append(Data(count: 32768 - p.count))
        let big = try CryptoKitSeal.seal(p, to: w.prekey, account: w.me.id, device: w.myDevice)
        #expect(NSEOpening.open(big, kind: .messages, ref: ref, rs: 41, prekey: w.prekey, snapshot: snapshot, pushSecret: pushSecret, nowMs: now) == .generic)
    }
}
