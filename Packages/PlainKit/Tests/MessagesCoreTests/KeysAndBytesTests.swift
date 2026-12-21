import Foundation
@testable import MessagesCore
import Testing

/// Milestone 1: key types and their storage classes (protocol §4), canonical bytes, signatures and
/// hashes (§3, §5, §7, §10, §12, §13), against docs/messages-fixtures/protocol-vectors.json.
@Suite struct KeysAndBytesTests {
    let v = Fixtures.vectors

    // MARK: primitives

    @Test func primitivesAreBigEndianAndStrict() throws {
        var w = ByteWriter()
        w.u8(1); w.u16(0x0203); w.u32(0x0405_0607); w.u64(0x0809_0A0B_0C0D_0E0F); w.label("ab")
        #expect(Hex.encode(w.data) == "0102030405060708090a0b0c0d0e0f026162")
        var r = ByteReader(w.data)
        #expect(try r.u8() == 1)
        #expect(try r.u16() == 0x0203)
        #expect(try r.u32() == 0x0405_0607)
        #expect(try r.u64() == 0x0809_0A0B_0C0D_0E0F)
        #expect(throws: CanonicalError.badLabel) { var c = r; try c.label("ac") }
        try r.label("ab")
        try r.finish()
        #expect(throws: CanonicalError.truncated) { var c = r; _ = try c.u8() }
        let short = ByteReader(Data([1]))
        #expect(throws: CanonicalError.trailingBytes) { try short.finish() }
        // A slice that does not start at index 0 reads the same.
        var sliced = ByteReader(Data([9, 9, 0, 7]).dropFirst(2))
        #expect(try sliced.u16() == 7)
    }

    @Test func idsAreLowercaseUUIDsOrderedBytewise() {
        let a = ID16(uuidString: "01a23e59-d788-77ed-85e7-19a7d552df44")!
        #expect(a.uuidString == "01a23e59-d788-77ed-85e7-19a7d552df44")
        #expect(ID16(a.bytes) == a)
        #expect(ID16(uuidString: "01A23E59-D788-77ED-85E7-19A7D552DF44") == nil)
        #expect(ID16(uuidString: "01a23e59d78877ed85e719a7d552df44") == nil)
        #expect(ID16(uuidString: "01a23e59-d788-77ed-85e7-19a7d552df4") == nil)
        #expect(ID16(Data(count: 15)) == nil)
        #expect(ID16(hi: 1, lo: 0) > ID16(hi: 0, lo: .max))
        #expect(ID16(hi: 1, lo: 1) < ID16(hi: 1, lo: 2))
    }

    @Test func base64URLHasOneSpellingPerValue() {
        #expect(Base64URL.encode(Data([0xFB, 0xFF])) == "-_8")
        #expect(Base64URL.decode("-_8") == Data([0xFB, 0xFF]))
        #expect(Base64URL.decode("-_8=") == nil)
        #expect(Base64URL.decode("+/8") == nil)
        #expect(Base64URL.decode("-_9") == nil)  // non-zero trailing bits
        #expect(Base64URL.decode("a") == nil)
        #expect(Base64URL.decode("") == Data())
    }

    // MARK: ids

    @Test func idsVector() {
        let a = v["ids", "account_a"].id, b = v["ids", "account_b"].id
        #expect(Identifiers.dmConversationID(a, b) == v["ids", "dm_conversation_id"].id)
        #expect(Identifiers.dmConversationID(b, a) == v["ids", "dm_conversation_id"].id)
        let client = v["ids", "client_id"].id
        #expect(Identifiers.clientIDTimestamp(client) == v["ids", "sender_ts"].num)
        // Not a UUIDv7: version 4, and a wrong variant.
        #expect(Identifiers.clientIDTimestamp(ID16(uuidString: "01a23e59-c47b-45d3-8778-748bb3e879c9")!) == nil)
        #expect(Identifiers.clientIDTimestamp(ID16(uuidString: "01a23e59-c47b-75d3-c778-748bb3e879c9")!) == nil)
        let made = Identifiers.makeClientID(nowMs: 1_796_342_400_123)
        #expect(Identifiers.clientIDTimestamp(made) == 1_796_342_400_123)
        #expect(made != Identifiers.makeClientID(nowMs: 1_796_342_400_123))
    }

    // MARK: device lists

    @Test func deviceListVector() throws {
        let d = v["device_list"]
        let key = try AccountKey(seed: d["account_key_seed"].hex)
        #expect(key.publicKey == d["account_key"].b32)
        #expect(try DeviceKey(seed: d["device_a1", "device_key_seed"].hex).publicKey == d["device_a1", "device_key"].b32)

        let v1 = try SignedDeviceList(dl: d["v1", "dl"].hex, sig: d["v1", "sig"].hex)
        #expect(v1.isSignedByOwnKey)
        #expect(v1.listHash == d["v1", "list_hash"].b32)
        #expect(v1.list.version == 1 && v1.list.prevHash.isZero && v1.list.devices.count == 1)
        #expect(v1.list.devices[0].deviceID == d["device_a1", "device_id"].id)
        // Producing identical canonical bytes from the fields.
        let rebuilt = try DeviceList(
            accountID: d["account_id"].id, accountKey: key.publicKey, version: 1, prevHash: .zero,
            issuedAt: v1.list.issuedAt,
            devices: [.init(deviceID: d["device_a1", "device_id"].id, deviceKey: d["device_a1", "device_key"].b32, addedIn: 1)]
        )
        #expect(rebuilt.encoded() == v1.dl)

        let v2 = try SignedDeviceList(dl: d["v2", "dl"].hex, sig: d["v2", "sig"].hex)
        #expect(v2.isSignedByOwnKey)
        #expect(v2.listHash == d["v2", "list_hash"].b32)
        #expect(v2.list.prevHash == v1.listHash)
        #expect(v2.list.devices.map(\.deviceID) == [d["device_a1", "device_id"].id, d["device_a2", "device_id"].id])
        #expect(v2.list.devices.map(\.addedIn) == [1, 2])
        #expect(v2.list.encoded() == v2.dl)

        // Our own signature over the same bytes verifies; it is not compared with the vector's.
        let signed = try SignedDeviceList(signing: v2.list, with: key)
        #expect(signed.isSignedByOwnKey && signed.dl == v2.dl)
        #expect(throws: CanonicalError.badValue) { _ = try SignedDeviceList(signing: v2.list, with: AccountKey()) }
        // One flipped signature bit, one flipped byte.
        var sig = v1.sig
        sig[10] ^= 1
        #expect(!(try SignedDeviceList(dl: v1.dl, sig: sig)).isSignedByOwnKey)
        var dl = v1.dl
        dl[25] ^= 1
        #expect(!(try SignedDeviceList(dl: dl, sig: v1.sig)).isSignedByOwnKey)
    }

    @Test func deviceListParserIsStrict() throws {
        let good = v["device_list", "v2", "dl"].hex
        #expect(throws: CanonicalError.trailingBytes) { _ = try DeviceList(parsing: good + Data([0])) }
        #expect(throws: CanonicalError.truncated) { _ = try DeviceList(parsing: good.dropLast()) }
        var label = good
        label[1] ^= 1
        #expect(throws: CanonicalError.badLabel) { _ = try DeviceList(parsing: label) }
        let list = try DeviceList(parsing: good)
        let a = list.devices[0], b = list.devices[1]
        func raw(_ entries: [DeviceList.Entry], n: Int? = nil, version: UInt64 = 2, prev: Bytes32? = nil) -> Data {
            var w = ByteWriter()
            w.label("plain.devicelist.v1"); w.id(list.accountID); w.b32(list.accountKey); w.u64(version)
            w.b32(prev ?? list.prevHash); w.u64(list.issuedAt); w.u8(UInt8(n ?? entries.count))
            for e in entries { w.id(e.deviceID); w.b32(e.deviceKey); w.u64(e.addedIn) }
            return w.data
        }
        #expect(try DeviceList(parsing: raw([a, b])) == list)
        #expect(throws: CanonicalError.unsorted) { _ = try DeviceList(parsing: raw([b, a])) }
        #expect(throws: CanonicalError.unsorted) { _ = try DeviceList(parsing: raw([a, a])) }
        #expect(throws: CanonicalError.badCount) { _ = try DeviceList(parsing: raw([], n: 0)) }
        let six = (0..<6).map { DeviceList.Entry(deviceID: id(UInt8($0)), deviceKey: a.deviceKey, addedIn: 1) }
        #expect(throws: CanonicalError.badCount) { _ = try DeviceList(parsing: raw(six)) }
        #expect(throws: CanonicalError.badValue) { _ = try DeviceList(parsing: raw([a], version: 0)) }
        #expect(throws: CanonicalError.badValue) { _ = try DeviceList(parsing: raw([a], version: 1)) }  // prev_hash not zero
        #expect(throws: CanonicalError.badValue) {
            _ = try DeviceList(parsing: raw([.init(deviceID: a.deviceID, deviceKey: a.deviceKey, addedIn: 3)]))
        }
        #expect(throws: CanonicalError.badLength) { _ = try SignedDeviceList(dl: good, sig: Data(count: 63)) }
    }

    @Test func rollbackVectorParses() throws {
        let v3 = try SignedDeviceList(dl: v["device_list_rollback", "v3", "dl"].hex, sig: v["device_list_rollback", "v3", "sig"].hex)
        #expect(v3.isSignedByOwnKey && v3.list.version == 3)
        #expect(v3.listHash == v["device_list_rollback", "v3", "list_hash"].b32)
        #expect(v3.list.prevHash == v["device_list", "v2", "list_hash"].b32)
        #expect(v3.list.devices.map(\.deviceID) == [v["device_list", "device_a1", "device_id"].id])
    }

    // MARK: prekeys

    @Test func prekeyVector() throws {
        let p = v["prekey"]
        let priv = try PrekeyPrivate(raw: p["prekey_private"].hex)
        #expect(priv.publicKey == p["prekey_pub"].b32)
        #expect(priv.prekeyID == p["prekey_id"].id)
        let signed = try SignedPrekey(pk: p["pk"].hex, sig: p["sig"].hex)
        #expect(signed.isSigned(by: p["device_key"].b32))
        #expect(!signed.isSigned(by: v["device_list", "device_a1", "device_key"].b32))
        #expect(signed.prekey.prekeyID == p["prekey_id"].id)
        #expect(signed.prekey.notBefore == p["not_before"].num && signed.prekey.notAfter == p["not_after"].num)
        let rebuilt = try Prekey(
            accountID: p["account_id"].id, deviceID: p["device_id"].id, listVersion: p["list_version"].num,
            prekeyPub: priv.publicKey, notBefore: p["not_before"].num
        )
        #expect(rebuilt.encoded() == signed.pk)
        let device = try DeviceKey(seed: p["device_key_seed"].hex)
        #expect(try SignedPrekey(signing: rebuilt, with: device).isSigned(by: device.publicKey))
        // The window is exactly 7 days.
        var bad = signed.pk
        bad[bad.count - 1] ^= 1
        #expect(throws: CanonicalError.badValue) { _ = try Prekey(parsing: bad) }
        #expect(throws: CanonicalError.trailingBytes) { _ = try Prekey(parsing: signed.pk + Data([0])) }
        #expect(signed.prekey.contains(p["not_before"].num) && !signed.prekey.contains(p["not_after"].num))
    }

    // MARK: commits

    @Test func commitVectors() throws {
        let deviceKey = v["commit_dm_create", "actor_device_key"].b32
        let dm = try SignedCommit(c: v["commit_dm_create", "c"].hex, sig: v["commit_dm_create", "sig"].hex)
        #expect(dm.isSigned(by: deviceKey))
        #expect(dm.commitHash == v["commit_dm_create", "commit_hash"].b32)
        #expect(dm.commit.kind == .dm && dm.commit.op == .create && dm.commit.predVersion == 0)
        #expect(dm.commit.conversationID == v["ids", "dm_conversation_id"].id)
        #expect(dm.commit.members == [
            Member(account: v["ids", "account_a"].id, role: .admin), Member(account: v["ids", "account_b"].id, role: .admin),
        ])
        #expect(dm.commit.encoded() == dm.c)

        let create = try SignedCommit(c: v["commit_create", "c"].hex, sig: v["commit_create", "sig"].hex)
        #expect(create.isSigned(by: deviceKey))
        #expect(create.commitHash == v["commit_create", "commit_hash"].b32)
        #expect(create.commit.kind == .group && create.commit.members.count == 3)
        #expect(create.commit.conversationID == v["commit_create", "conversation_id"].id)

        let add = try SignedCommit(c: v["commit_add", "c"].hex, sig: v["commit_add", "sig"].hex)
        #expect(add.isSigned(by: deviceKey))
        #expect(add.commitHash == v["commit_add", "commit_hash"].b32)
        #expect(add.commit.predHash == create.commitHash && add.commit.newVersion == 2 && add.commit.op == .add)
        #expect(add.commit.targets == [v["commit_add", "added"].id] && add.commit.members.count == 4)
        let rebuilt = try Commit(
            conversationID: add.commit.conversationID, kind: .group, predVersion: 1, predHash: create.commitHash, op: .add,
            actorAccount: add.commit.actorAccount, actorDevice: add.commit.actorDevice, issuedAt: add.commit.issuedAt,
            targets: add.commit.targets, members: add.commit.members.reversed()
        )
        #expect(rebuilt.encoded() == add.c)
    }

    @Test func commitParserIsStrict() throws {
        let good = v["commit_add", "c"].hex
        let c = try Commit(parsing: good)
        #expect(throws: CanonicalError.trailingBytes) { _ = try Commit(parsing: good + Data([0])) }
        func raw(_ edit: (inout [UInt8]) -> Void) -> Data {
            var b = [UInt8](good)
            edit(&b)
            return Data(b)
        }
        // Offsets: label 16, conversation 16, kind at 32, pred_version 33..40, pred_hash 41..72,
        // new_version 73..80, op at 81.
        #expect(throws: CanonicalError.badEnum) { _ = try Commit(parsing: raw { $0[32] = 3 }) }
        #expect(throws: CanonicalError.badEnum) { _ = try Commit(parsing: raw { $0[81] = 7 }) }
        #expect(throws: CanonicalError.badValue) { _ = try Commit(parsing: raw { $0[80] = 9 }) }  // new != pred + 1
        #expect(throws: CanonicalError.badEnum) { _ = try Commit(parsing: raw { $0[$0.count - 1] = 3 }) }  // role
        // Members out of order.
        let swapped = try? Commit(
            conversationID: c.conversationID, kind: .group, predVersion: 1, predHash: c.predHash, op: .add,
            actorAccount: c.actorAccount, actorDevice: c.actorDevice, issuedAt: c.issuedAt, targets: c.targets,
            members: c.members
        )
        var bytes = [UInt8](swapped!.encoded())
        let m = bytes.count - 4 * 17
        let first = Array(bytes[m..<m + 17])
        bytes.replaceSubrange(m..<m + 17, with: bytes[m + 17..<m + 34])
        bytes.replaceSubrange(m + 17..<m + 34, with: first)
        #expect(throws: CanonicalError.unsorted) { _ = try Commit(parsing: Data(bytes)) }
        #expect(throws: CanonicalError.unsorted) {
            _ = try Commit(
                conversationID: c.conversationID, kind: .group, predVersion: 1, predHash: c.predHash, op: .add,
                actorAccount: c.actorAccount, actorDevice: c.actorDevice, issuedAt: 0, targets: [id(1), id(1)], members: []
            )
        }
        // A create names no predecessor.
        #expect(throws: CanonicalError.badValue) {
            _ = try Commit(
                conversationID: c.conversationID, kind: .group, predVersion: 0, predHash: c.predHash, op: .create,
                actorAccount: c.actorAccount, actorDevice: c.actorDevice, issuedAt: 0, targets: [], members: c.members
            )
        }
    }

    // MARK: hashes

    @Test func safetyNumberVector() {
        let s = v["safety_number"]
        let a = (account: s["account_a"].id, key: s["account_key_a"].b32)
        let b = (account: s["account_b"].id, key: s["account_key_b"].b32)
        #expect(SafetyNumber.fingerprint(account: a.account, accountKey: a.key) == s["fingerprint_a"].str)
        #expect(SafetyNumber.fingerprint(account: b.account, accountKey: b.key) == s["fingerprint_b"].str)
        #expect(SafetyNumber.number(a, b) == s["safety_number"].str)
        #expect(SafetyNumber.number(b, a) == s["safety_number"].str)
        #expect(SafetyNumber.codeFingerprint(accountKey: a.key) == s["code_fingerprint_a_base64url"].str)
    }

    @Test func pushRefAndSnapshotMACVectors() {
        #expect(
            PushRef.ref(pushSecret: v["push_ref", "push_secret"].hex, conversation: v["push_ref", "conversation_id"].id)
                == v["push_ref", "ref_base64url"].str
        )
        #expect(
            TrustSnapshotFile.mac(key: v["snapshot_mac", "key"].hex, json: Data(v["snapshot_mac", "json_utf8"].str.utf8))
                == v["snapshot_mac", "mac"].b32
        )
    }

    @Test func bundleHashOfTheFixture() throws {
        let f = try Fixtures.json("bundle-request.json")
        guard case .array(let envelopes) = f["envelopes"] else { Issue.record("no envelopes"); return }
        let input = BundleHashInput(
            clientID: f["client_id"].uuid, conversationID: f["conversation_id"].uuid,
            membershipVersion: f["membership_version"].num, membershipHash: Bytes32(f["membership_hash"].b64)!,
            retractSeq: nil, excluded: [],
            // Given out of order: the hash sorts by device id.
            envelopes: envelopes.reversed().map {
                .init(
                    deviceID: $0["device_id"].uuid, prekeyID: ID16($0["prekey_id"].b64)!,
                    envelopeClass: EnvelopeClass(wireName: $0["class"].str)!, notify: Notify(wireName: $0["notify"].str)!,
                    enc: Bytes32($0["enc"].b64)!, ct: $0["ct"].b64
                )
            }
        )
        #expect(try input.hash() == Bytes32(f["hash"].b64)!)
        let twice = BundleHashInput(
            clientID: input.clientID, conversationID: input.conversationID, membershipVersion: 1,
            membershipHash: input.membershipHash, retractSeq: nil, excluded: [],
            envelopes: [input.envelopes[0], input.envelopes[0]]
        )
        #expect(throws: CanonicalError.unsorted) { _ = try twice.hash() }
    }

    @Test func reportManifestOfTheFixture() throws {
        let f = try Fixtures.json("report-request.json")
        guard case .array(let items) = f["items"] else { Issue.record("no items"); return }
        let item = items[0]
        let h = item["h"].b64, body = item["body"].b64, sig = item["sig"].b64
        let header = try EnvelopeHeader(parsing: h)
        #expect(Int(header.bodyLen) == body.count && Crypto.sha256(body) == header.bodyHash)
        #expect(header.conversationID == f["conversation_id"].uuid)
        let manifest = try ReportManifest(
            reportID: f["report_id"].uuid, reporterAccount: header.recipientAccount, reporterDevice: header.recipientDevice,
            conversationID: f["conversation_id"].uuid, category: UInt8(f["category"].num), note: f["note"].str,
            reportedAccounts: [f["reported_account_ids"].uuidList[0]],
            items: [.init(role: .chosen, itemHash: ReportManifest.itemHash(header: h, body: body, sig: sig))],
            createdAt: f["created_at"].num
        )
        #expect(manifest.encoded() == f["_manifest_hex"].hex)
        let reporter = try DeviceKey(seed: f["_reporter_device_key_seed_hex"].hex)
        #expect(Crypto.verify(signature: f["manifest_sig"].b64, over: manifest.encoded(), key: reporter.publicKey))
    }

    /// report-gaps: a profile report's manifest (`plain.report.v2`) is the same bytes on the
    /// server (Go `TestReportProfileVector`, same constants).
    @Test func reportManifestWithAProfile() throws {
        func uuid(_ s: String) throws -> ID16 { try #require(ID16(uuidString: s)) }
        let profile = ReportManifest.Profile(handle: "ana", name: "Ana Ñ")
        #expect(profile.hash.raw.map { String(format: "%02x", $0) }.joined() == "b8d492a73a8a4c09cbb694e38d349ad22b9022e43daed809a61b79a5d8678624")
        let manifest = try ReportManifest(
            reportID: try uuid("018f2f6e-0000-7000-8000-000000000001"), reporterAccount: try uuid("018f2f6e-0000-7000-8000-000000000002"),
            reporterDevice: try uuid("018f2f6e-0000-7000-8000-000000000003"), conversationID: try uuid("00000000-0000-0000-0000-000000000000"),
            category: 4, note: "", reportedAccounts: [try uuid("018f2f6e-0000-7000-8000-000000000004")], items: [], profile: profile,
            createdAt: 1_796_342_400_000
        )
        #expect(Crypto.sha256(manifest.encoded()).raw.map { String(format: "%02x", $0) }.joined()
            == "5d9112da93cbffd08696790b70b77b788ece6ae55215339d618eb7c6385edaab")
        // The handle rules' shape, as the server's: no leading "_" or ".", no "..".
        for bad in ["_ana", ".ana", "an..a", "ana.", "Ana", "an"] {
            #expect(throws: CanonicalError.badValue) {
                _ = try ReportManifest(
                    reportID: try uuid("018f2f6e-0000-7000-8000-000000000001"), reporterAccount: try uuid("018f2f6e-0000-7000-8000-000000000002"),
                    reporterDevice: try uuid("018f2f6e-0000-7000-8000-000000000003"), conversationID: try uuid("00000000-0000-0000-0000-000000000000"),
                    category: 4, note: "", reportedAccounts: [try uuid("018f2f6e-0000-7000-8000-000000000004")], items: [],
                    profile: .init(handle: bad, name: ""), createdAt: 1
                )
            }
        }
        // A profile names one person; without one a report needs an item.
        #expect(throws: CanonicalError.badCount) {
            _ = try ReportManifest(
                reportID: try uuid("018f2f6e-0000-7000-8000-000000000001"), reporterAccount: try uuid("018f2f6e-0000-7000-8000-000000000002"),
                reporterDevice: try uuid("018f2f6e-0000-7000-8000-000000000003"), conversationID: try uuid("00000000-0000-0000-0000-000000000000"),
                category: 4, note: "", reportedAccounts: [try uuid("018f2f6e-0000-7000-8000-000000000004")], items: [], createdAt: 1
            )
        }
    }

    // MARK: storage classes

    @Test func storageClassesFollowTheSpecTable() {
        let account = id(7)
        let all: [SecretItem] = [.accountKey(account), .deviceKey, .prekey(id(9)), .session, .pushSecret, .snapshotKey]
        #expect(all.map(\.account) == [
            "account-key.07070707070707070707070707070707", "device-key", "prekey.09090909090909090909090909090909",
            "session", "push-secret", "snapshot-key",
        ])
        for item in all {
            if case .accountKey = item {
                #expect(item.group == .appOnly && item.accessibility == .whenUnlocked && item.synchronizable)
            } else {
                #expect(item.group == .shared && item.accessibility == .afterFirstUnlockThisDeviceOnly && !item.synchronizable)
            }
        }
        #if canImport(Security)
        let config = KeychainConfiguration(bundlePrefix: "com.example.plain", appGroup: "T.app", sharedGroup: "T.shared")
        let key = KeychainAttributes(.accountKey(account), config)
        #expect(key.service == "com.example.plain.messages" && key.accessGroup == "T.app")
        #expect(key.accessible == .whenUnlocked && key.synchronizable)
        let device = KeychainAttributes(.deviceKey, config)
        #expect(device.accessGroup == "T.shared" && device.accessible == .afterFirstUnlockThisDeviceOnly && !device.synchronizable)
        // Plain Dev and Plain never share an item.
        let dev = KeychainConfiguration(bundlePrefix: "com.example.plain.dev", appGroup: "T.dev", sharedGroup: "T.dev.shared")
        #expect(KeychainAttributes(.deviceKey, dev) != device)
        let ext = KeychainSecretStore(configuration: config, process: .appExtension)
        #expect(throws: SecretStoreError.appOnly) { _ = try ext.read(.accountKey(account)) }
        #expect(throws: SecretStoreError.badLength) { try ext.write(.session, Data(count: 31)) }
        #endif
    }

    @Test func storeKeepsTheRulesOfSection4() throws {
        let store = InMemorySecretStore()
        let account = id(1)
        let accountKey = AccountKey(), deviceKey = DeviceKey(), prekey = PrekeyPrivate()
        try store.store(accountKey, account: account)
        try store.store(deviceKey)
        try store.store(prekey)
        try store.write(.session, Crypto.random32())
        try store.write(.pushSecret, Crypto.random32())
        try store.write(.snapshotKey, Crypto.random32())
        #expect(try store.accountKey(account, signing: accountKey.publicKey) == accountKey)
        #expect(try store.accountKeys(account) == [accountKey])
        #expect(try store.deviceKey() == deviceKey)
        #expect(try store.prekey(prekey.prekeyID) == prekey)
        #expect(try store.prekeyIDs() == [prekey.prekeyID])
        #expect(throws: SecretStoreError.badLength) { try store.write(.session, Data(count: 33)) }

        // An extension sees the shared items and never the account key (rule 2).
        let ext = store.view(as: .appExtension)
        #expect(try ext.deviceKey() == deviceKey)
        #expect(throws: SecretStoreError.appOnly) { _ = try ext.accountKeys(account) }
        #expect(throws: SecretStoreError.appOnly) { _ = try ext.accountKey(account, signing: accountKey.publicKey) }
        #expect(throws: SecretStoreError.appOnly) { try ext.delete(.accountKey(account)) }

        // Sign Out deletes every ThisDeviceOnly item and keeps the account key (rule 4).
        try store.deleteDeviceItems()
        #expect(try store.deviceKey() == nil && store.prekeyIDs().isEmpty && store.read(.session) == nil)
        #expect(try store.read(.pushSecret) == nil && store.read(.snapshotKey) == nil)
        #expect(try store.accountKeys(account) == [accountKey])
        // Delete Account deletes it too.
        try store.deleteEverything(account: account)
        #expect(try store.accountKeys(account).isEmpty)
    }

    /// Each account key has its own synced item, which nothing writes over: a second key stands
    /// beside the first, the older builds' single item moves only off a key named as retired,
    /// and a retired key leaves.
    @Test func everyAccountKeyHasItsOwnSyncedItem() throws {
        let store = InMemorySecretStore()
        let account = id(2)
        let (first, second, third) = (AccountKey(), AccountKey(), AccountKey())
        try store.store(first, account: account)
        let item = SecretItem.syncedAccountKey(account, first.publicKey)
        #expect(item.account == "account-key.\(account.hex).\(first.publicKey.hex)")
        #expect(item.group == .appOnly && item.accessibility == .whenUnlocked && item.synchronizable)
        #expect(try store.read(.accountKey(account)) == first.signing.seed)

        // A key whose replaced key is not named: beside the first, the single item unmoved.
        try store.store(second, account: account)
        #expect(Set(try store.accountKeys(account).map(\.publicKey)) == [first.publicKey, second.publicKey])
        #expect(try store.read(.accountKey(account)) == first.signing.seed)
        #expect(try store.accountKey(account, signing: second.publicKey) == second)

        // Retiring the first: the single item moves, and the retired key leaves.
        try store.store(third, account: account, retiring: first.publicKey)
        try store.forgetRetiredAccountKey(first.publicKey, account: account)
        #expect(try store.read(.accountKey(account)) == third.signing.seed)
        #expect(try store.accountKey(account, signing: first.publicKey) == nil)
        #expect(Set(try store.accountKeys(account).map(\.publicKey)) == [second.publicKey, third.publicKey])

        // An item whose name disagrees with its key is not that key.
        try store.write(.syncedAccountKey(account, first.publicKey), second.signing.seed)
        #expect(try store.accountKey(account, signing: first.publicKey) == nil)
        #expect(!(try store.accountKeys(account).contains { $0.publicKey == first.publicKey }))

        try store.deleteEverything(account: account)
        #expect(try store.accountKeys(account).isEmpty && store.syncedAccountKeyIDs(account).isEmpty)
    }

    @Test(.timeLimit(.minutes(2)))
    func storeDoesNotOverwriteUnreadableLegacyAccountKey() throws {
        let store = InMemorySecretStore()
        let account = id(3)
        let newer = AccountKey()
        let older = AccountKey()
        try store.store(newer, account: account)
        #expect(try store.read(.accountKey(account)) == newer.signing.seed)

        final class FailOnce: @unchecked Sendable {
            private let lock = NSLock()
            private var remaining = 1
            func take() -> Bool {
                lock.lock()
                defer { lock.unlock() }
                guard remaining > 0 else { return false }
                remaining -= 1
                return true
            }
        }
        let failOnce = FailOnce()
        store.refusesRead = { item in
            if case .accountKey(let id) = item, id == account {
                return failOnce.take()
            }
            return false
        }

        // Reading legacy `.accountKey(account)` fails once: must write the synced key
        // without overwriting the existing legacy `.accountKey(account)`.
        try store.store(older, account: account)
        store.refusesRead = nil

        #expect(try store.accountKey(account, signing: older.publicKey) == older)
        #expect(try store.read(.accountKey(account)) == newer.signing.seed)
    }
}

extension JSONValue {
    var uuidList: [ID16] {
        guard case .array(let a) = self else { fatalError("not an array") }
        return a.map(\.uuid)
    }
}
