import Foundation
@testable import MessagesCore
import Testing

/// Every JSON fixture of wire §16 except those other tests check.
let wireFixtureNames: [String] = {
    let all = (try? FileManager.default.contentsOfDirectory(atPath: Fixtures.directory.path)) ?? []
    // Not wire models: `ai-reports.json` (BrowserCoreTests), Site Comments' `comment-*`
    // (SiteCommentsClientTests), decrypted `body-*` (BodyFixtureTests), and `accept-proof.json`
    // (AcceptStatementTests).
    let others: Set = ["protocol-vectors.json", "ai-reports.json", "accept-proof.json"]
    return all.filter { $0.hasSuffix(".json") && !others.contains($0) && !$0.hasPrefix("comment-") && !$0.hasPrefix("body-") }.sorted()
}()

/// The wire models (wire §3 to §14) against every fixture of wire §16: decode, re-encode with the
/// same members, and check the real hashes and signatures they carry.
@Suite struct WireTests {
    static func model(for name: String) -> (any Wire.Model.Type)? {
        switch name {
        case "ack-request.json": return Wire.AckRequest.self
        case "ack-response.json": return Wire.AckResponse.self
        case "attachment-download-response.json": return Wire.AttachmentDownloadResponse.self
        case "attachment-finalize-response.json": return Wire.AttachmentFinalizeResponse.self
        case "attachment-reserve-request.json": return Wire.AttachmentReserveRequest.self
        case "attachment-reserve-response.json": return Wire.AttachmentReserveResponse.self
        case "bundle-duplicate.json", "bundle-response.json": return Wire.BundleResponse.self
        case "bundle-request.json": return Wire.BundleRequest.self
        case "commit-create-request.json": return Wire.CommitRequest.self
        case "devices-get.json": return Wire.DevicesResponse.self
        case "error-devices-changed.json", "error-expired.json", "error-id-reused.json", "error-membership-stale.json",
             "error-rate-limited.json":
            return Wire.ErrorBody.self
        case "invite-create-response.json": return Wire.InviteCreateResponse.self
        case "invite-preview.json": return Wire.InvitePreview.self
        case "push-clear.json", "push-fetch-hint.json", "push-mention.json", "push-message.json", "push-unsend.json":
            return Wire.PushPayload.self
        case "queue-page.json": return Wire.QueuePage.self
        case "queue-row.json": return Wire.QueueRow.self
        case "report-request.json": return Wire.ReportRequest.self
        case "unread.json": return Wire.UnreadResponse.self
        default: return nil
        }
    }

    static var fixtures: [String] { wireFixtureNames }

    private func decode<T: Decodable>(_ type: T.Type, _ name: String) throws -> T {
        try Wire.decode(type, from: try Fixtures.data(name))
    }

    /// The fixtures' notes are dropped.
    private func roundTrip<T: Wire.Model>(_ type: T.Type, _ name: String) throws {
        let data = try Fixtures.data(name)
        let value = try Wire.decode(type, from: data)
        let encoded = try Wire.encode(value)
        #expect(try StrictJSON.parse(encoded).sameValue(as: try StrictJSON.parse(data).withoutNotes), "\(name)")
        #expect(try Wire.decode(type, from: encoded) == value, "\(name)")
    }

    @Test(arguments: wireFixtureNames)
    func fixtureDecodesAndReencodesWithTheSameMembers(name: String) throws {
        let type = try #require(Self.model(for: name), "no model for \(name)")
        try roundTrip(type, name)
    }

    @Test func everyFixtureIsCovered() {
        #expect(Self.fixtures.count == 27)
        #expect(Self.fixtures.allSatisfy { Self.model(for: $0) != nil })
    }

    // MARK: Real crypto in the fixtures

    private var keys: JSONValue { try! Fixtures.json("bundle-request.json")["_keys"] }
    private var anaPhoneKey: Bytes32 { try! DeviceKey(seed: keys["ana_phone_device_key_seed"].hex).publicKey }

    @Test func bundleHashRecomputes() throws {
        let b = try decode(Wire.BundleRequest.self, "bundle-request.json")
        let input = try b.hashInput()
        #expect(try input.hash() == b.hash.bytes32())
        #expect(b.retractSeq == nil && b.excluded.isEmpty && b.membershipVersion == 1)
        #expect(Set(b.envelopes.map(\.envelopeClass)) == [.selfCopy, .message])
        // Building the body from its hash input gives the same members.
        let rebuilt = try StrictJSON.parse(try Wire.encode(try Wire.BundleRequest(input)))
        #expect(try rebuilt.sameValue(as: Fixtures.json("bundle-request.json").withoutNotes))
    }

    @Test func devicesGetListAndPrekeysVerify() throws {
        let r = try decode(Wire.DevicesResponse.self, "devices-get.json")
        let list = try #require(try r.list?.parsed())
        #expect(list.isSignedByOwnKey && list.list.accountID == r.accountID && !r.deleted && r.handle == "ben")
        let devices = try #require(r.devices)
        #expect(devices.count == 1)
        let device = devices[0]
        let deviceKey = try #require(list.list.device(device.deviceID)?.deviceKey)
        #expect(device.prekeys.count == 2)
        var ids = [ID16]()
        for p in device.prekeys {
            let signed = try p.parsed()
            #expect(signed.isSigned(by: deviceKey))
            #expect(signed.prekey.accountID == r.accountID && signed.prekey.deviceID == device.deviceID)
            #expect(signed.prekey.prekeyID == Identifiers.prekeyID(signed.prekey.prekeyPub))
            ids.append(signed.prekey.prekeyID)
        }
        // Ana's bundle sealed to Ben's phone with the first of them.
        let bundle = try decode(Wire.BundleRequest.self, "bundle-request.json")
        let toBen = try #require(bundle.envelopes.first { $0.deviceID == device.deviceID })
        #expect(try ids.first == toBen.prekeyID.id16())
    }

    @Test func devicesChangedListAndPrekeysVerify() throws {
        let e = try decode(Wire.ErrorBody.self, "error-devices-changed.json")
        #expect(e.error == .devicesChanged)
        let account = try #require(e.accounts?.first)
        let list = try account.list.parsed()
        #expect(list.isSignedByOwnKey && list.list.accountID == account.accountID)
        for d in account.devices {
            let key = try #require(list.list.device(d.deviceID)?.deviceKey)
            for p in d.prekeys { #expect(try p.parsed().isSigned(by: key)) }
        }
    }

    @Test func commitsParseVerifyAndChain() throws {
        let create = try decode(Wire.CommitRequest.self, "commit-create-request.json")
        let c = try create.parsed()
        #expect(try c.commitHash.hex == Fixtures.json("commit-create-request.json")["_commit_hash_hex"].str)
        #expect(c.commit.predVersion == 0 && c.commit.newVersion == 1 && c.commit.kind == .group)
        #expect(c.commit.actorDevice == keys["ana_phone_device_id"].uuid && c.isSigned(by: anaPhoneKey))
        #expect(create.bundle == nil)

        let stale = try decode(Wire.ErrorBody.self, "error-membership-stale.json")
        #expect(stale.error == .membershipStale && stale.membershipVersion == 2)
        let next = try #require(try stale.commits?.first?.parsed())
        #expect(next.commit.predHash == c.commitHash && next.commit.predVersion == 1)
        #expect(next.commit.conversationID == c.commit.conversationID && next.isSigned(by: anaPhoneKey))
        #expect(stale.commits?.first?.seq == 8)
    }

    @Test func queuePageRowsDecodeToTheirKinds() throws {
        let page = try decode(Wire.QueuePage.self, "queue-page.json")
        #expect(page.rows.map(\.kind) == ["envelope", "commit", "device_list"])
        #expect(page.rows.map(\.q) == [18, 19, 20] && page.head == 20 && page.expiredThrough == 0)
        let retired = try page.retiredPrekeys.map { try $0.prekeyID.id16() }
        #expect(retired.count == 1 && page.retiredPrekeys[0].watermark == 17)

        guard case .envelope(let env) = page.rows[0], case .commit(let commit) = page.rows[1],
              case .deviceList(let dl) = page.rows[2]
        else { Issue.record("wrong kinds"); return }
        // The envelope row carries Ana's envelope to Ben's phone from the bundle fixture.
        let bundle = try decode(Wire.BundleRequest.self, "bundle-request.json")
        let sent = try #require(bundle.envelopes.first { $0.deviceID == keys["ben_phone_device_id"].uuid })
        #expect(try env.sealed() == sent.sealed())
        #expect(env.prekeyID == sent.prekeyID)
        let f = env.fields
        #expect(f.q == 18 && f.seq == 42 && f.clientID == bundle.clientID && f.conversationID == bundle.conversationID)
        #expect(f.senderAccount == keys["ana_account"].uuid && f.senderDevice == keys["ana_phone_device_id"].uuid)
        #expect(f.envelopeClass == .message && f.notify == .normal && f.retractSeq == nil)
        // The single-row fetch returns the same row.
        #expect(try decode(Wire.QueueRow.self, "queue-row.json") == page.rows[0])

        let create = try decode(Wire.CommitRequest.self, "commit-create-request.json").parsed()
        #expect(try commit.parsed() == create)
        #expect(commit.seq == 1)

        let list = try dl.list.parsed()
        #expect(list.isSignedByOwnKey && list.list.accountID == dl.accountID && dl.accountID == keys["ana_account"].uuid)
        #expect(list.list.device(keys["ana_phone_device_id"].uuid)?.deviceKey == anaPhoneKey)
    }

    @Test func pushPayloadsSplitAndReference() throws {
        let fixture = try Fixtures.json("push-message.json")
        let m = try decode(Wire.PushPayload.self, "push-message.json")
        #expect(m.p.k == .messages && m.aps.sound == "default" && m.aps.relevanceScore == 0.8 && m.aps.badge == 3)
        let (prekeyID, sealed) = try #require(try m.p.envelope())
        let bundle = try decode(Wire.BundleRequest.self, "bundle-request.json")
        let sent = try #require(bundle.envelopes.first { $0.deviceID == keys["ben_phone_device_id"].uuid })
        #expect(try prekeyID == sent.prekeyID.id16())
        #expect(try sealed == sent.sealed())
        #expect(m.p.r == PushRef.ref(pushSecret: fixture["_push_secret_hex"].hex, conversation: bundle.conversationID))
        #expect(m.aps.threadID == m.p.r && m.aps.targetContentID == m.p.r)

        let hint = try decode(Wire.PushPayload.self, "push-fetch-hint.json")
        #expect(hint.p.e == nil)
        #expect(try hint.p.envelope() == nil)
        #expect(try hint.p.f == decode(Wire.QueueRow.self, "queue-row.json").q)
        let clear = try decode(Wire.PushPayload.self, "push-clear.json")
        #expect(clear.p.k == .clear && clear.aps.relevanceScore == nil && clear.p.n == nil && clear.aps.sound == nil)
        #expect(try decode(Wire.PushPayload.self, "push-mention.json").aps.relevanceScore == 1)
        #expect(try decode(Wire.PushPayload.self, "push-unsend.json").p.k == .unsend)
        // An `e` too short for its prefix fails.
        let short = Data(#"{"k":"m","r":"x","s":1,"rs":0,"n":1,"w":0,"e":"AAAA"}"#.utf8)
        #expect(throws: CanonicalError.badLength) { _ = try Wire.decode(Wire.PushPayload.Info.self, from: short).envelope() }
    }

    @Test func reportManifestMatchesAndVerifies() throws {
        let fixture = try Fixtures.json("report-request.json")
        let r = try decode(Wire.ReportRequest.self, "report-request.json")
        let manifest = try r.manifest(reporterAccount: keys["ben_account"].uuid, reporterDevice: keys["ben_phone_device_id"].uuid)
        #expect(manifest.encoded() == fixture["_manifest_hex"].hex)
        let reporter = try DeviceKey(seed: fixture["_reporter_device_key_seed_hex"].hex)
        #expect(Crypto.verify(signature: r.manifestSig.data, over: manifest.encoded(), key: reporter.publicKey))
    }

    @Test func errorBodiesCarryTheirDetails() throws {
        let reused = try decode(Wire.ErrorBody.self, "error-id-reused.json")
        #expect(reused.error == .idReused && reused.seq == 42)
        let rate = try decode(Wire.ErrorBody.self, "error-rate-limited.json")
        #expect(rate.error == .rateLimited && rate.retryAfterS == 12)
        let expired = try decode(Wire.ErrorBody.self, "error-expired.json")
        #expect(expired.error == .expired && expired.commits == nil)
        #expect(try expired.existingCommit() == nil)
        let future = try Wire.decode(Wire.ErrorBody.self, from: Data(#"{"error":"brand_new","message":"m"}"#.utf8))
        #expect(future.error == .unknown("brand_new") && future.error.wireName == "brand_new")
        for name in ["internal", "device_id_reused", "send_banned", "idempotency_in_progress", "quota"] {
            #expect(Wire.ErrorCode(wireName: name).wireName == name)
            #expect(Wire.ErrorCode(wireName: name) != .unknown(name))
        }
    }

    // MARK: Event stream

    private static let expectedEvents = ["meta", "row 18", "row 19", "heartbeat", "read", "rollover"]

    private func summary(_ events: [Wire.Event]) -> [String] {
        events.map {
            switch $0 {
            case .meta: "meta"
            case .row(let r): "row \(r.q)"
            case .heartbeat: "heartbeat"
            case .read: "read"
            case .rollover: "rollover"
            default: "other"
            }
        }
    }

    @Test func eventStreamParsesWholeAndByteByByte() throws {
        let bytes = try Fixtures.data("events.sse")
        var whole = Wire.EventStreamParser()
        let all = whole.feed(bytes)
        #expect(summary(all) == Self.expectedEvents)
        #expect(whole.lastEventID == "19")

        var byByte = Wire.EventStreamParser()
        var one = [Wire.Event]()
        for b in bytes { one += byByte.feed([b]) }
        #expect(one == all)

        var crlf = Wire.EventStreamParser()
        let converted = Data(bytes.flatMap { $0 == 0x0A ? [0x0D, 0x0A] : [$0] })
        let split = crlf.feed(converted.prefix(700)) + crlf.feed(converted.dropFirst(700))
        #expect(split == all)

        guard case .meta(let meta) = all[0], case .read(let read) = all[4] else { Issue.record("wrong events"); return }
        #expect(meta.generation == 7 && meta.head == 19 && meta.retiredPrekeys.first?.watermark == 17)
        #expect(read.seq == 42)
        #expect(try all[1] == .row(decode(Wire.QueueRow.self, "queue-row.json")))
    }

    @Test func eventStreamToleratesUnknownAndMalformedEvents() {
        var p = Wire.EventStreamParser()
        let text = """
            : just a comment
            event: future_thing
            data: {"x":1}

            event: resync
            data: {"head":40}

            event: replaced
            data: {"generation":9}

            event: row
            data: {"kind":"envelope","q":1}

            event: row
            data: {"kind":"envelope","q":2,"se

            event: row
            data: {"kind":"envelope"}

            event: revoked
            data: {}

            event: meta

            data: {"kind":"later","q":3}


            """
        let events = p.feed(Data(text.utf8))
        #expect(events == [.unknown("future_thing"), .resync(head: 40), .replaced(generation: 9), .row(.unknown(kind: "envelope", q: 1)), .malformed("row"), .malformed("row"), .revoked, .unknown("message")])
        #expect(p.feed(Data("event: row\nid: 8\n\n".utf8)) == [.malformed("row")])
        // Another event with no data is not dispatched, and a partial line waits for its end.
        let partial = p.feed(Data("event: row\ndata: {\"kind\":\"void\",\"q\":5,\"at\":1}".utf8))
        let rest = p.feed(Data("\n\n".utf8))
        #expect(partial.isEmpty && rest.count == 1)
    }

    // MARK: JSON rules (wire §3)

    @Test func duplicateMembersAreRefused() {
        #expect(throws: JSONError.duplicateMember) { try Wire.decode(Wire.AckRequest.self, from: Data(#"{"through":1,"through":2}"#.utf8)) }
    }

    @Test func unknownMembersAreIgnored() throws {
        let a = try Wire.decode(Wire.AckRequest.self, from: Data(#"{"through":3,"later":{"x":[1,true,null]}}"#.utf8))
        #expect(a.through == 3)
    }

    @Test func unknownRowKindsDecodeWhenTheyHaveQ() throws {
        let row = try Wire.decode(Wire.QueueRow.self, from: Data(#"{"kind":"future","q":7,"at":1,"x":"y"}"#.utf8))
        #expect(row == .unknown(kind: "future", q: 7) && row.q == 7)
        #expect(throws: (any Error).self) { try Wire.decode(Wire.QueueRow.self, from: Data(#"{"kind":"future"}"#.utf8)) }
        let page = Data(#"{"rows":[{"kind":"void","q":1,"at":2},{"kind":"x","q":2}],"head":2,"expired_through":0,"retired_prekeys":[]}"#.utf8)
        #expect(try Wire.decode(Wire.QueuePage.self, from: page).rows.map(\.q) == [1, 2])
    }

    @Test func aRowThatDoesNotReadKeepsItsPlaceInThePage() throws {
        let page = try decode(Wire.QueuePage.self, "queue-page.json")
        guard case .envelope(let whole) = page.rows[0] else { Issue.record("no envelope"); return }
        func damaged(_ member: String, _ value: Any) throws -> Wire.QueueRow {
            var row = try #require(try JSONSerialization.jsonObject(with: Fixtures.data("queue-row.json")) as? [String: Any])
            row[member] = value
            return try Wire.decode(Wire.QueueRow.self, from: JSONSerialization.data(withJSONObject: row))
        }
        for (member, value) in [("ct", "!!" as Any), ("enc", 1), ("prekey_id", NSNull()), ("notify", "later"), ("retract_seq", "x")] {
            guard case .envelope(let row) = try damaged(member, value) else { Issue.record("\(member) lost the envelope"); continue }
            #expect(row.q == whole.q && row.seq == whole.seq && row.clientID == whole.clientID && row.senderAccount == whole.senderAccount)
            #expect(throws: (any Error).self) { try row.sealed() }
            #expect(throws: (any Error).self) { try row.prekey() }
        }
        #expect(try damaged("class", "later") == .unknown(kind: "envelope", q: whole.q))
        #expect(try damaged("client_id", "x") == .unknown(kind: "envelope", q: whole.q))
        #expect(throws: (any Error).self) { try damaged("q", "x") }
        let block = Data(#"{"kind":"block","q":4,"at":1,"account_id":"x","blocked":true}"#.utf8)
        #expect(try Wire.decode(Wire.QueueRow.self, from: block) == .unknown(kind: "block", q: 4))
    }

    @Test func idsAndBinaryAreStrict() throws {
        let upper = #"{"attachment_id":"62737D7E-BAB3-400A-A0A4-B8184844B2CF","size":1,"expires_at":2}"#
        #expect(throws: (any Error).self) { try Wire.decode(Wire.AttachmentFinalizeResponse.self, from: Data(upper.utf8)) }
        let padded = #"{"prekey_id":"50J5CHcUHL9BatQAsI-WUA==","watermark":1}"#
        #expect(throws: (any Error).self) { try Wire.decode(Wire.RetiredPrekey.self, from: Data(padded.utf8)) }
        let std = #"{"prekey_id":"50J5CHcUHL9BatQAsI+WUA","watermark":1}"#
        #expect(throws: (any Error).self) { try Wire.decode(Wire.RetiredPrekey.self, from: Data(std.utf8)) }
        let r = try Wire.decode(Wire.RetiredPrekey.self, from: Data(#"{"prekey_id":"AAAA","watermark":1}"#.utf8))
        #expect(throws: CanonicalError.badLength) { try r.prekeyID.id16() }
        // Attachment `sha256` is standard base64 with padding, and nothing else.
        let urlSafe = #"{"conversation_id":"06dfb466-6e95-8bc3-a0ab-bee80129ff95","kind":"image","sha256":"uwU-yaH2qt9zf8keiy4JQ3UwbPHY9XGEf5KRNUjrQtM","size":1}"#
        #expect(throws: (any Error).self) { try Wire.decode(Wire.AttachmentReserveRequest.self, from: Data(urlSafe.utf8)) }
    }

    @Test func numbersAreIntegersBelow2To53() throws {
        #expect(throws: (any Error).self) { try Wire.decode(Wire.AckRequest.self, from: Data(#"{"through":9007199254740992}"#.utf8)) }
        #expect(throws: (any Error).self) { try Wire.decode(Wire.AckRequest.self, from: Data(#"{"through":1.5}"#.utf8)) }
        #expect(throws: (any Error).self) { try Wire.decode(Wire.AckRequest.self, from: Data(#"{"through":-1}"#.utf8)) }
        #expect(try Wire.decode(Wire.AckRequest.self, from: Data(#"{"through":9007199254740991}"#.utf8)).through == 9_007_199_254_740_991)
    }

    @Test func nullMembersStayExplicit() throws {
        let r = try Wire.decode(Wire.CommitResponse.self, from: Data(#"{"seq":1,"membership_version":2,"bundle_seq":null,"duplicate":false}"#.utf8))
        #expect(r.bundleSeq == nil)
        #expect(try StrictJSON.parse(try Wire.encode(r)).member("bundle_seq") == .null)
        #expect(try StrictJSON.parse(try Wire.encode(Wire.MuteRequest(until: nil))).member("until") == .null)
        #expect(throws: (any Error).self) {
            try Wire.decode(Wire.CommitResponse.self, from: Data(#"{"seq":1,"membership_version":2,"duplicate":false}"#.utf8))
        }
    }

    @Test func pushRegistrationActivityTagTriState() throws {
        let secret = Data(repeating: 9, count: 32)
        let pushTok = String(repeating: "ab", count: 32)
        let actTok = String(repeating: "cd", count: 32)
        let tag = "acctTag_0123456789abcd"

        let absent = Wire.PushRegistration(token: pushTok, environment: .production, pushSecret: secret, filtering: false)
        let absentData = try Wire.encode(absent)
        let absentJSON = try StrictJSON.parse(absentData)
        #expect(absentJSON.member("activity_token") == nil)
        #expect(absentJSON.member("activity_tag") == nil)
        let absentDecoded = try Wire.decode(Wire.PushRegistration.self, from: absentData)
        #expect(absentDecoded == absent)
        #expect(absentDecoded.activityToken == nil)
        #expect(absentDecoded.activityTag == nil)

        let cleared = Wire.PushRegistration(
            token: pushTok, environment: .sandbox, pushSecret: secret, filtering: false,
            activityToken: .clear, activityTag: .clear
        )
        let clearedData = try Wire.encode(cleared)
        let clearedJSON = try StrictJSON.parse(clearedData)
        #expect(clearedJSON.member("activity_token") == .null)
        #expect(clearedJSON.member("activity_tag") == .null)
        let clearedDecoded = try Wire.decode(Wire.PushRegistration.self, from: clearedData)
        #expect(clearedDecoded == cleared)
        #expect(clearedDecoded.activityToken == .clear)
        #expect(clearedDecoded.activityTag == .clear)

        let set = Wire.PushRegistration(
            token: pushTok, environment: .production, pushSecret: secret, filtering: true,
            activityToken: .set(actTok), activityTag: .set(tag)
        )
        let setData = try Wire.encode(set)
        let setJSON = try StrictJSON.parse(setData)
        #expect(setJSON.member("activity_token") == .string(actTok))
        #expect(setJSON.member("activity_tag") == .string(tag))
        let setDecoded = try Wire.decode(Wire.PushRegistration.self, from: setData)
        #expect(setDecoded == set)
        #expect(setDecoded.activityToken == .set(actTok))
        #expect(setDecoded.activityTag == .set(tag))

        // Mixed states: absent activity_tag stays nil when activity_token is set, and vice versa.
        let tokenOnly = Wire.PushRegistration(
            token: pushTok, environment: .production, pushSecret: secret, filtering: false,
            activityToken: .set(actTok), activityTag: nil
        )
        let tokenOnlyData = try Wire.encode(tokenOnly)
        let tokenOnlyJSON = try StrictJSON.parse(tokenOnlyData)
        #expect(tokenOnlyJSON.member("activity_token") == .string(actTok))
        #expect(tokenOnlyJSON.member("activity_tag") == nil)
        let tokenOnlyDecoded = try Wire.decode(Wire.PushRegistration.self, from: tokenOnlyData)
        #expect(tokenOnlyDecoded.activityToken == .set(actTok))
        #expect(tokenOnlyDecoded.activityTag == nil)
    }

    // MARK: Fuzz

    @Test func mutatedFixturesNeverCrash() throws {
        var rng = SeededRNG(4)
        let inputs = try Self.fixtures.map { ($0, try Fixtures.data($0)) } + [("events.sse", try Fixtures.data("events.sse"))]
        for round in 0..<4000 {
            let (name, original) = inputs[round % inputs.count]
            var bytes = [UInt8](original)
            for _ in 0..<Int.random(in: 1...4, using: &rng) {
                let i = Int.random(in: 0..<bytes.count, using: &rng)
                switch Int.random(in: 0..<4, using: &rng) {
                case 0: bytes[i] = UInt8.random(in: 0...255, using: &rng)
                case 1: bytes.remove(at: i)
                case 2: bytes.insert([UInt8(ascii: "\""), UInt8(ascii: ","), UInt8(ascii: "}"), 0x0A, 0xFF].randomElement(using: &rng)!, at: i)
                default: bytes[i] = [UInt8(ascii: "0"), UInt8(ascii: "A"), UInt8(ascii: "-"), UInt8(ascii: ":")].randomElement(using: &rng)!
                }
                if bytes.isEmpty { bytes = [0x7B] }
            }
            let data = Data(bytes)
            if let type = Self.model(for: name) {
                _ = try? decodeAny(type, data)
            } else {
                var p = Wire.EventStreamParser()
                let cut = Int.random(in: 0...bytes.count, using: &rng)
                _ = p.feed(data.prefix(cut)) + p.feed(data.dropFirst(cut))
            }
        }
    }

    private func decodeAny<T: Wire.Model>(_ type: T.Type, _ data: Data) throws -> T { try Wire.decode(type, from: data) }
}
