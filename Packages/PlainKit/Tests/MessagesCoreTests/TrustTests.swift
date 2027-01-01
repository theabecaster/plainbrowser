import Foundation
@testable import MessagesCore
import Testing

struct TestAccount {
    let id: ID16
    var key = AccountKey()
    var devices: [ID16: DeviceKey] = [:]
    var head: SignedDeviceList

    init(_ n: UInt8, device: ID16? = nil) {
        id = MessagesCoreTests.id(n)
        let d = device ?? ID16.random()
        let dk = DeviceKey()
        devices[d] = dk
        head = try! SignedDeviceList(
            signing: try! DeviceListBuilder.first(account: id, accountKey: key.publicKey, device: (d, dk.publicKey), nowMs: 1), with: key
        )
    }

    var firstDevice: ID16 { head.list.devices[0].deviceID }

    @discardableResult mutating func publish(adding: [ID16] = [], removing: Set<ID16> = []) -> SignedDeviceList {
        var new = [DeviceListBuilder.NewDevice]()
        for d in adding {
            let k = DeviceKey()
            devices[d] = k
            new.append((d, k.publicKey))
        }
        head = try! SignedDeviceList(signing: try! DeviceListBuilder.next(after: head, adding: new, removing: removing, nowMs: 2), with: key)
        return head
    }

    @discardableResult mutating func replaceKey(newDevice: ID16) -> SignedDeviceList {
        let k = AccountKey(), dk = DeviceKey()
        devices[newDevice] = dk
        head = try! SignedDeviceList(
            signing: try! DeviceListBuilder.replacement(after: head, newAccountKey: k.publicKey, newDevice: (newDevice, dk.publicKey), nowMs: 3),
            with: k
        )
        key = k
        return head
    }
}

/// Device-list chains, pinning, rollback, revocation and key replacement (protocol §5, §6).
@Suite struct TrustTests {
    let v = Fixtures.vectors
    let now: UInt64 = 1_796_342_400_000

    private func vector(_ path: String...) throws -> SignedDeviceList {
        var node = v
        for p in path { node = node[p] }
        return try SignedDeviceList(dl: node["dl"].hex, sig: node["sig"].hex)
    }

    @Test func rollbackVector() throws {
        let v1 = try vector("device_list", "v1"), v2 = try vector("device_list", "v2"), v3 = try vector("device_list_rollback", "v3")
        let a2 = v["device_list", "device_a2", "device_id"].id
        var trust = try ContactTrust(firstContact: v1)
        #expect(trust.state == .tofu)
        #expect({ trust.offer([v3], source: .outOfBand(nowMs: now)) == .refused(.missingVersions(after: 1)) }())
        #expect({ trust.offer([v2, v3], source: .outOfBand(nowMs: now)) == .accepted(added: [], removed: [a2]) }())
        let before = trust
        #expect({ trust.offer([v2], source: .outOfBand(nowMs: now)) == .refused(.serverBehind) }())
        #expect(trust == before)
        #expect(trust.head.list.version == 3)
    }

    @Test func firstContactAndPassportCode() throws {
        let ana = TestAccount(1)
        let fp = SafetyNumber.codeFingerprint(accountKey: ana.key.publicKey)
        #expect(try ContactTrust(firstContact: ana.head, codeFingerprint: fp).state == .verified)
        #expect(throws: ContactTrust.PinError.fingerprintMismatch) {
            _ = try ContactTrust(firstContact: ana.head, codeFingerprint: SafetyNumber.codeFingerprint(accountKey: AccountKey().publicKey))
        }
        let forged = try SignedDeviceList(dl: ana.head.dl, sig: Data(count: 64))
        #expect(throws: ContactTrust.PinError.badSignature) { _ = try ContactTrust(firstContact: forged) }
    }

    @Test func aNewerListMustExtendTheChain() throws {
        var ana = TestAccount(1)
        var trust = try ContactTrust(firstContact: ana.head)
        let d1 = ana.firstDevice, d2 = id(0x22)
        let v1 = ana.head
        let v2 = ana.publish(adding: [d2])
        #expect({ trust.offer([v2], source: .queueRow(q: 4)) == .accepted(added: [d2], removed: []) }())
        #expect({ trust.offer([v2], source: .queueRow(q: 5)) == .unchanged }())

        // Another account, a bad signature, a kept device with another key, a wrong added_in.
        #expect({ trust.offer([TestAccount(2).head], source: .queueRow(q: 6)) == .refused(.wrongAccount) }())
        func signed(_ devices: [DeviceList.Entry], prev: SignedDeviceList? = nil, key: AccountKey? = nil) -> SignedDeviceList {
            let p = prev ?? v2
            return try! SignedDeviceList(
                signing: try! DeviceList(
                    accountID: ana.id, accountKey: (key ?? ana.key).publicKey, version: p.list.version + 1, prevHash: p.listHash,
                    issuedAt: 9, devices: devices
                ), with: key ?? ana.key
            )
        }
        let kept = v2.list.devices
        let good = signed(kept + [.init(deviceID: id(0x33), deviceKey: DeviceKey().publicKey, addedIn: 3)])
        #expect(try { trust.offer([try SignedDeviceList(dl: good.dl, sig: v2.sig)], source: .queueRow(q: 6)) == .refused(.badSignature) }())
        let swapped = signed([.init(deviceID: d1, deviceKey: DeviceKey().publicKey, addedIn: 1), kept.first { $0.deviceID == d2 }!])
        #expect({ trust.offer([swapped], source: .queueRow(q: 6)) == .refused(.keptDeviceChanged) }())
        let backdated = signed(kept + [.init(deviceID: id(0x33), deviceKey: DeviceKey().publicKey, addedIn: 2)])
        #expect({ trust.offer([backdated], source: .queueRow(q: 6)) == .refused(.badAddedIn) }())
        // Same version with other bytes, and a prev_hash that leads elsewhere: forks.
        let other = signed(v1.list.devices + [.init(deviceID: id(0x44), deviceKey: DeviceKey().publicKey, addedIn: 2)], prev: v1)
        #expect({ trust.offer([other], source: .queueRow(q: 6)) == .refused(.fork) }())
        #expect({ trust.offer([signed(kept, prev: other)], source: .queueRow(q: 6)) == .refused(.fork) }())
        #expect(trust.head.listHash == v2.listHash && trust.state == .tofu)

        let v3 = ana.publish(removing: [d2])
        #expect({ trust.offer([v3], source: .queueRow(q: 7)) == .accepted(added: [], removed: [d2]) }())
        let back = signed(v3.list.devices + [.init(deviceID: d2, deviceKey: DeviceKey().publicKey, addedIn: 4)], prev: v3)
        #expect({ trust.offer([back], source: .queueRow(q: 8)) == .refused(.removedDeviceReturned) }())
    }

    /// Protocol §15: an envelope before and after the `device_list` row, with the list also learned
    /// out of band.
    @Test func revocationTakesEffectAtAPlaceInTheQueue() throws {
        var ana = TestAccount(1)
        let d1 = ana.firstDevice, d2 = id(0x22)
        ana.publish(adding: [d2])
        var trust = try ContactTrust(firstContact: ana.head)
        let key2 = ana.devices[d2]!.publicKey
        let v3 = ana.publish(removing: [d2])

        // Learned out of band (a 409): used for sending at once, pending for receiving.
        #expect({ trust.offer([v3], source: .outOfBand(nowMs: now)) == .accepted(added: [], removed: [d2]) }())
        #expect(trust.sendDevices?.map(\.deviceID) == [d1])
        #expect(trust.senderDevice(d2, queue: 10, nowMs: now) == .trusted(key2))
        // Outside the queue only the current list counts.
        #expect(trust.senderDevice(d2, queue: nil, nowMs: now) == .unknown)
        // The row arrives at q 12: envelopes before it verify, at or after it do not.
        #expect({ trust.offer([v3], source: .queueRow(q: 12)) == .unchanged }())
        #expect(trust.removed[d2] == .atQueue(12))
        #expect(trust.senderDevice(d2, queue: 11, nowMs: now) == .trusted(key2))
        #expect(trust.senderDevice(d2, queue: 12, nowMs: now) == .unknown)
        #expect(trust.senderDevice(d2, queue: 13, nowMs: now) == .unknown)
        #expect(trust.commitActorKey(d2, queue: 11, nowMs: now) == key2 && trust.commitActorKey(d2, queue: 13, nowMs: now) == nil)
        #expect(trust.historicalDeviceKey(d2) == key2)

        // A pending removal whose row never arrives becomes final after 30 days.
        var late = try ContactTrust(firstContact: try vector("device_list", "v1"))
        _ = late.offer([try vector("device_list", "v2"), try vector("device_list_rollback", "v3")], source: .outOfBand(nowMs: now))
        let a2 = v["device_list", "device_a2", "device_id"].id
        #expect(late.senderDevice(a2, queue: 99, nowMs: now + 30 * 86_400_000 - 1) != .unknown)
        #expect(late.senderDevice(a2, queue: 99, nowMs: now + 30 * 86_400_000) == .unknown)
    }

    /// Protocol §15.
    @Test func aLosingListShownByAHostileServerIsAForkThenChanged() throws {
        var ana = TestAccount(1)
        let v1 = ana.head
        var loser = ana
        let honest = ana.publish(adding: [id(0x22)])
        let hostile = loser.publish(adding: [id(0x66)])  // signed, lost the compare-and-set, never published
        var trust = try ContactTrust(firstContact: v1)
        #expect({ trust.offer([honest], source: .queueRow(q: 3)) == .accepted(added: [id(0x22)], removed: []) }())
        #expect({ trust.offer([hostile], source: .outOfBand(nowMs: now)) == .refused(.fork) }())
        #expect(trust.state == .tofu && trust.head.listHash == honest.listHash)

        // The server's chain from version 1 verifies and leaves the accepted chain: `changed`, with
        // one Accept. Nothing is sent meanwhile; envelopes from the candidate are held.
        #expect({ trust.offerServerChain([v1, hostile], source: .outOfBand(nowMs: now)) == .changed(.devicesChanged) }())
        #expect(trust.state == .changed && trust.sendDevices == nil && trust.pinnedKey == ana.key.publicKey)
        #expect(trust.senderDevice(id(0x66), queue: 9, nowMs: now) == .candidate(loser.devices[id(0x66)]!.publicKey))
        #expect(trust.senderDevice(id(0x22), queue: 9, nowMs: now) == .unknown)
        trust.accept(verified: false)
        #expect(trust.state == .tofu && trust.head.listHash == hostile.listHash)
        // Every device of the old chain that the new head lacks is removed.
        #expect(trust.removed[id(0x22)] != nil)
        #expect(trust.senderDevice(id(0x66), queue: 9, nowMs: now) == .trusted(loser.devices[id(0x66)]!.publicKey))
        // A chain that does not verify, or whose head brings back a removed device, is refused.
        var broken = try ContactTrust(firstContact: v1)
        #expect({ broken.offerServerChain([hostile], source: .outOfBand(nowMs: now)) == .refused(.badChain) }())
    }

    @Test func keyReplacementNeedsAcceptAndTheOldKeyNeverReturns() throws {
        var ana = TestAccount(1)
        let old = ana
        let d1 = ana.firstDevice
        var trust = try ContactTrust(firstContact: ana.head)
        let replaced = ana.replaceKey(newDevice: id(0x77))
        #expect({ trust.offer([replaced], source: .queueRow(q: 20)) == .changed(.identityChanged) }())
        #expect(trust.state == .changed && trust.pinnedKey == old.key.publicKey && trust.sendDevices == nil)
        #expect(trust.commitActorKey(id(0x77), queue: 21, nowMs: now) == nil)
        let next = ana.publish(adding: [id(0x78)])
        #expect({ trust.offer([next], source: .queueRow(q: 22)) == .changed(.identityChanged) }())
        trust.accept(verified: true)
        #expect(trust.state == .verified && trust.pinnedKey == ana.key.publicKey && trust.head.listHash == next.listHash)
        // The old device is removed at the queue number of the row that carried the candidate.
        #expect(trust.removed[d1] == .atQueue(20))
        #expect(trust.senderDevice(d1, queue: 19, nowMs: now) != .unknown && trust.senderDevice(d1, queue: 20, nowMs: now) == .unknown)
        // Rollback across a replacement: a list signed by the replaced key is refused forever.
        var stale = old
        let oldKeyList = try SignedDeviceList(
            signing: try DeviceList(
                accountID: ana.id, accountKey: old.key.publicKey, version: next.list.version + 1, prevHash: next.listHash, issuedAt: 5,
                devices: [.init(deviceID: id(0x79), deviceKey: DeviceKey().publicKey, addedIn: next.list.version + 1)]
            ), with: old.key
        )
        #expect({ trust.offer([oldKeyList], source: .queueRow(q: 30)) == .refused(.retiredKey) }())
        _ = stale.publish(adding: [id(0x7A)])
        #expect({ trust.offerServerChain([old.head, stale.head], source: .outOfBand(nowMs: now)) == .refused(.retiredKey) }())
        // A replacement must bring exactly one new device id.
        var reuse = try ContactTrust(firstContact: old.head)
        let k = AccountKey()
        let bad = try SignedDeviceList(
            signing: try DeviceList(
                accountID: ana.id, accountKey: k.publicKey, version: 2, prevHash: old.head.listHash, issuedAt: 5,
                devices: [.init(deviceID: d1, deviceKey: DeviceKey().publicKey, addedIn: 2)]
            ), with: k
        )
        #expect({ reuse.offer([bad], source: .queueRow(q: 2)) == .refused(.badReplacement) }())
    }

    /// An accepted replacement stays accepted, its removals keep their places, and the old key
    /// stays retired; replaying the stored chain through `offer` would make it a candidate again.
    @Test func theStoredPinReadsBackAsItWas() throws {
        var ana = TestAccount(1)
        let old = ana
        let d1 = ana.firstDevice
        var trust = try ContactTrust(firstContact: ana.head)
        let replaced = ana.replaceKey(newDevice: id(0x77))
        #expect({ trust.offer([replaced], source: .queueRow(q: 20)) == .changed(.identityChanged) }())
        let waiting = try ContactTrust(record: trust.record())
        #expect(waiting == trust && waiting.state == .changed && waiting.candidate?.positions[2] == .queueRow(q: 20))
        trust.accept(verified: false)
        let back = try ContactTrust(record: trust.record())
        #expect(back == trust)
        #expect(back.state == .tofu && back.pinnedKey == ana.key.publicKey && back.removed[d1] == .atQueue(20))
        #expect(back.sendDevices?.map(\.deviceID) == [id(0x77)])
        #expect(back.retiredKeys.contains(old.key.publicKey))
        var replayed = try ContactTrust(firstContact: old.head)
        #expect({ replayed.offer([replaced], source: .outOfBand(nowMs: 0)) == .changed(.identityChanged) }())
        // A pin stored before the record existed takes its stored chain as accepted.
        let legacy = try ContactTrust(storedChain: [old.head, replaced], state: .tofu, removed: [])
        #expect(legacy.state == .tofu && legacy.pinnedKey == ana.key.publicKey && legacy.retiredKeys == [old.key.publicKey])
        #expect(legacy.senderDevice(id(0x77), queue: 30, nowMs: now) != .unknown)
        #expect(legacy.senderDevice(d1, queue: 30, nowMs: now) == .unknown)
        var tampered = try #require(try JSONSerialization.jsonObject(with: back.record()) as? [String: Any])
        tampered["pinnedKey"] = old.key.publicKey.raw.base64EncodedString()
        #expect(throws: TrustRecordError.malformed) {
            _ = try ContactTrust(record: try JSONSerialization.data(withJSONObject: tampered))
        }
        // So is one whose device key or retired keys disagree with the signed lists.
        var swapped = try #require(try JSONSerialization.jsonObject(with: back.record()) as? [String: Any])
        swapped["known"] = [id(0x77).uuidString: DeviceKey().publicKey.raw.base64EncodedString()]
        #expect(throws: TrustRecordError.malformed) { _ = try ContactTrust(record: try JSONSerialization.data(withJSONObject: swapped)) }
        var unretired = try #require(try JSONSerialization.jsonObject(with: back.record()) as? [String: Any])
        unretired["retired"] = [String]()
        #expect(throws: TrustRecordError.malformed) { _ = try ContactTrust(record: try JSONSerialization.data(withJSONObject: unretired)) }
    }

    /// The stored candidate keeps the id's other key until Accept.
    @Test func aForkCandidateWithAReusedDeviceIdIsStored() throws {
        let ana = TestAccount(1)
        var trust = try ContactTrust(firstContact: ana.head)
        let other = try SignedDeviceList(
            signing: try DeviceListBuilder.first(account: ana.id, accountKey: ana.key.publicKey, device: (ana.firstDevice, DeviceKey().publicKey), nowMs: 9),
            with: ana.key
        )
        #expect({ trust.offerServerChain([other], source: .outOfBand(nowMs: now)) == .changed(.devicesChanged) }())
        #expect(try ContactTrust(record: trust.record()) == trust)
    }

    /// First learned out of band, then from its `device_list` row: it takes the row's place, and
    /// the stored pin keeps it.
    @Test func aRemovalLearnedTwiceSettlesAtItsRow() throws {
        var ana = TestAccount(1)
        let d1 = ana.firstDevice
        ana.publish(adding: [id(0x21)])
        var trust = try ContactTrust(firstContact: ana.head)
        let removing = ana.publish(removing: [d1])
        #expect({ trust.offer([removing], source: .outOfBand(nowMs: now)) == .accepted(added: [], removed: [d1]) }())
        #expect(trust.removed[d1] == .pending(learnedAtMs: now))
        let before = trust
        #expect({ trust.offer([removing], source: .queueRow(q: 40)) == .unchanged }())
        #expect(trust != before && trust.removed[d1] == .atQueue(40))
        #expect(try ContactTrust(record: trust.record()).removed[d1] == .atQueue(40))
    }

    /// Also while the candidate waits for Accept, and when it was first learned out of band.
    @Test func candidateRemovalsKeepTheirQueuePositions() throws {
        var ana = TestAccount(1)
        let d1 = ana.firstDevice
        var trust = try ContactTrust(firstContact: ana.head)
        let v2 = ana.replaceKey(newDevice: id(0x77))
        #expect({ trust.offer([v2], source: .outOfBand(nowMs: now)) == .changed(.identityChanged) }())
        #expect({ trust.offer([v2], source: .queueRow(q: 20)) == .unchanged }())
        trust.accept(verified: false)
        // The old device left at q 20, not "pending": envelopes at or after it are refused at once.
        #expect(trust.removed[d1] == .atQueue(20))
        #expect(trust.senderDevice(d1, queue: 19, nowMs: now) != .unknown && trust.senderDevice(d1, queue: 21, nowMs: now) == .unknown)
    }

    @Test func candidateChainRemovalsUseEachRowsPosition() throws {
        var ana = TestAccount(1)
        var trust = try ContactTrust(firstContact: ana.head)
        let v2 = ana.replaceKey(newDevice: id(0x77))
        let v3 = ana.publish(adding: [id(0x78)])
        let v4 = ana.publish(removing: [id(0x77)])
        #expect({ trust.offer([v2], source: .queueRow(q: 20)) == .changed(.identityChanged) }())
        #expect({ trust.offer([v3], source: .queueRow(q: 25)) == .changed(.identityChanged) }())
        #expect({ trust.offer([v4], source: .queueRow(q: 30)) == .changed(.identityChanged) }())
        trust.accept(verified: false)
        // The device removed by version 4 left at q 30: what it signed at q 21 to 29 still verifies.
        #expect(trust.removed[id(0x77)] == .atQueue(30))
        #expect(trust.senderDevice(id(0x77), queue: 29, nowMs: now) != .unknown && trust.senderDevice(id(0x77), queue: 30, nowMs: now) == .unknown)
        #expect(trust.head.listHash == v4.listHash)
    }

    @Test func pendingAndForkCandidateRemovalsKeepTheirOwnPositions() throws {
        // A replacement learned out of band whose row never came, then a later list by its row: the
        // old device stays pending; only the later list's removal gets the row's position.
        var ana = TestAccount(1)
        let d1 = ana.firstDevice
        var trust = try ContactTrust(firstContact: ana.head)
        let v2 = ana.replaceKey(newDevice: id(0x77))
        let v3 = ana.publish(adding: [id(0x78)])
        _ = trust.offer([v2], source: .outOfBand(nowMs: now))
        _ = trust.offer([v3], source: .queueRow(q: 30))
        trust.accept(verified: false)
        #expect(trust.removed[d1] == .pending(learnedAtMs: now))

        // A fork candidate extended while it waits: the device its later list drops leaves at that
        // list's row; the old chain's devices leave where the candidate arrived.
        var ben = TestAccount(2)
        let b1 = ben.head
        var hostile = ben
        let honest = ben.publish(adding: [id(0x22)])
        let h2 = hostile.publish(adding: [id(0x66)])
        var t = try ContactTrust(firstContact: b1)
        _ = t.offer([honest], source: .queueRow(q: 3))
        #expect({ t.offerServerChain([b1, h2], source: .queueRow(q: 20)) == .changed(.devicesChanged) }())
        let h3 = hostile.publish(removing: [id(0x66)])
        #expect({ t.offer([h3], source: .queueRow(q: 30)) == .changed(.devicesChanged) }())
        t.accept(verified: false)
        #expect(t.removed[id(0x22)] == .atQueue(20) && t.removed[id(0x66)] == .atQueue(30))
    }

    @Test func historyWalksBackByHashAcrossKeys() throws {
        var ana = TestAccount(1)
        let v1 = ana.head
        let d1 = ana.firstDevice
        let v2 = ana.replaceKey(newDevice: id(0x77))
        let v3 = ana.publish(adding: [id(0x78)])
        var trust = try ContactTrust(firstContact: v3)
        #expect(trust.historicalDeviceKey(d1) == nil)
        #expect({ !trust.addHistory([v1]) }())  // does not link to v3
        #expect({ trust.addHistory([v1, v2]) }())
        #expect(trust.historicalDeviceKey(d1) == v1.list.devices[0].deviceKey)
        // History is for old commits only, never for envelopes.
        #expect(trust.senderDevice(d1, queue: 1, nowMs: now) == .unknown)
        // With history held, a server that is behind is recognised.
        #expect({ trust.offer([v2], source: .outOfBand(nowMs: now)) == .refused(.serverBehind) }())
    }

    @Test func enrollmentListOfAReturningPhone() throws {
        var me = TestAccount(1)
        let old = me.firstDevice, other = id(0x22), gone = id(0x33)
        me.publish(adding: [other, gone])
        var own = try ContactTrust(firstContact: me.head)
        let removed = me.publish(removing: [gone])
        _ = own.offer([removed], source: .queueRow(q: 3))
        var server = me
        server.head = own.chain[0]
        let new: DeviceListBuilder.NewDevice = (id(0x99), DeviceKey().publicKey)
        let list = try DeviceListBuilder.enrollment(
            serverHead: server.head, newDevice: new, previousDevice: old, ownRemoved: Set(own.removed.keys), nowMs: now
        )
        // Adds the new device, drops the phone's previous id, and removes `gone` again.
        #expect(list.devices.map(\.deviceID) == [other, id(0x99)])
        #expect(list.version == server.head.list.version + 1 && list.prevHash == server.head.listHash)

        // The cap of 5: the user picks one to replace.
        var full = TestAccount(2)
        full.publish(adding: [id(1), id(2), id(3), id(4)])
        #expect(throws: DeviceListBuildError.self) {
            _ = try DeviceListBuilder.enrollment(serverHead: full.head, newDevice: new, previousDevice: nil, ownRemoved: [], nowMs: 1)
        }
        let replaced = try DeviceListBuilder.enrollment(
            serverHead: full.head, newDevice: new, previousDevice: nil, ownRemoved: [], replacing: id(4), nowMs: 1
        )
        #expect(replaced.devices.count == 5 && replaced.device(id(4)) == nil)
        let single = TestAccount(3)
        #expect(throws: DeviceListBuildError.wouldBeEmpty) {
            _ = try DeviceListBuilder.next(after: single.head, removing: [single.firstDevice], nowMs: 1)
        }
    }

    @Test func ownChainBehindIsAdoptedWithoutAPrompt() throws {
        var me = TestAccount(1)
        let v1 = me.head
        var own = try ContactTrust(firstContact: v1)
        let v2 = me.publish(adding: [id(0x22)])
        _ = own.offer([v2], source: .queueRow(q: 2))
        #expect({ own.adoptOwnChain([v1]) }())
        #expect(own.head.listHash == v1.listHash && own.state == .tofu && own.removed[id(0x22)] != nil)
        // A chain under another key is never adopted.
        #expect({ !own.adoptOwnChain([TestAccount(1).head]) }())
    }

    @Test func prekeySelectionWindowsAndDeletion() throws {
        let ana = TestAccount(1)
        let device = ana.head.list.devices[0], dk = ana.devices[device.deviceID]!
        let week = MessagesRules.prekeyWindowMs
        func prekey(_ start: UInt64, listVersion: UInt64 = 1, key: DeviceKey? = nil, account: ID16? = nil) -> SignedPrekey {
            try! SignedPrekey(
                signing: try! Prekey(accountID: account ?? ana.id, deviceID: device.deviceID, listVersion: listVersion, prekeyPub: PrekeyPrivate().publicKey, notBefore: start),
                with: key ?? dk
            )
        }
        let current = prekey(now - 1000), next = prekey(now - 1000 + week)
        func select(_ offered: [SignedPrekey], at t: UInt64? = nil) -> Result<SignedPrekey, PrekeyRules.Refusal> {
            PrekeyRules.select(from: offered, device: device, account: ana.id, acceptedListVersion: 1, nowMs: t ?? now)
        }
        #expect(select([next, current]) == .success(current))
        #expect(select([current, next], at: now + week) == .success(next))
        #expect(select([next]) == .failure(.noCurrentPrekey))
        // A wrong signature, another account, a list version above the accepted one.
        #expect(select([prekey(now - 1000, key: DeviceKey())]) == .failure(.noCurrentPrekey))
        #expect(select([prekey(now - 1000, account: id(9))]) == .failure(.noCurrentPrekey))
        #expect(select([prekey(now - 1000, listVersion: 2)]) == .failure(.needNewerList))

        // Five windows ahead, each starting where the previous one ends.
        let fresh = PrekeyRules.windowsToCreate(existing: [], nowMs: now)
        #expect(fresh == (0..<5).map { now + UInt64($0) * week })
        let held = [current.prekey, next.prekey]
        #expect(PrekeyRules.windowsToCreate(existing: held, nowMs: now) == (2..<5).map { now - 1000 + UInt64($0) * week })
        #expect(PrekeyRules.windowsToCreate(existing: held, nowMs: now + 3 * week).first == now + 3 * week)

        // Deletion at the watermark, with no clock; and the hard limit.
        let p1 = id(1), p2 = id(2), p3 = id(3)
        let mine: [(id: ID16, notAfter: UInt64)] = [(p1, now), (p2, now), (p3, now - Keeping.standard.prekeyHardDeleteMs)]
        let retired: [(id: ID16, watermark: UInt64)] = [(p1, 17), (p2, 18)]
        #expect(PrekeyRules.deletable(held: mine, retired: retired, queueCommitted: 17, nowMs: now) == [p1, p3])
        #expect(PrekeyRules.deletable(held: mine, retired: retired, queueCommitted: 16, nowMs: now - 1) == [])
    }

    /// The window starts a little ahead of the sender's clock: used when no server time is known
    /// and it starts within the allowance; never further ahead, never an expired one, and a current
    /// window wins.
    @Test func prekeySelectionAllowsASlowClockWithinTheAllowance() throws {
        let ana = TestAccount(1)
        let device = ana.head.list.devices[0], dk = ana.devices[device.deviceID]!
        let week = MessagesRules.prekeyWindowMs, minute: UInt64 = 60_000
        let allowance = MessagesRules.prekeyClockAllowanceMs
        func prekey(_ start: UInt64) -> SignedPrekey {
            try! SignedPrekey(
                signing: try! Prekey(accountID: ana.id, deviceID: device.deviceID, listVersion: 1, prekeyPub: PrekeyPrivate().publicKey, notBefore: start),
                with: dk
            )
        }
        func select(_ offered: [SignedPrekey], at t: UInt64, allowance a: UInt64 = allowance) -> Result<SignedPrekey, PrekeyRules.Refusal> {
            PrekeyRules.select(from: offered, device: device, account: ana.id, acceptedListVersion: 1, nowMs: t, aheadAllowanceMs: a)
        }
        // The recipient's first window starts at its now; the sender's clock is 5 minutes slow.
        let first = prekey(now), second = prekey(now + week)
        #expect(select([second, first], at: now - 5 * minute) == .success(first), "5 minutes slow: the window just ahead")
        #expect(select([first], at: now - 5 * minute, allowance: 0) == .failure(.noCurrentPrekey), "no allowance (server time known): none")
        // The sender 5 minutes fast: the current window, as always.
        #expect(select([second, first], at: now + 5 * minute) == .success(first))
        // Exactly at the allowance: used; beyond it: none.
        #expect(select([first], at: now - allowance) == .success(first), "exactly the allowance ahead")
        #expect(select([first], at: now - allowance - 1) == .failure(.noCurrentPrekey), "further ahead than the allowance")
        // Of two windows ahead within reach, the earliest.
        let early = prekey(now + 2 * minute), late = prekey(now + 4 * minute)
        #expect(select([late, early], at: now) == .success(early))
        // Never an expired window, even inside the allowance's reach.
        let old = prekey(now - week)
        #expect(select([old], at: now + minute) == .failure(.noCurrentPrekey), "expired")
        // A current window wins over one just ahead.
        let current = prekey(now - 1000), soon = prekey(now + 2 * minute)
        #expect(select([soon, current], at: now) == .success(current))
    }

    /// The send waits for that member, named `waiting`; the sender's own other devices never make
    /// it look sent.
    @Test func aMemberWithNoUsablePrekeyIsWaitedFor() throws {
        let ana = TestAccount(1), ben = TestAccount(2)
        let trust: [ID16: ContactTrust] = [ana.id: try ContactTrust(firstContact: ana.head), ben.id: try ContactTrust(firstContact: ben.head)]
        let minute: UInt64 = 60_000
        func offered(_ account: ID16, _ device: ID16) -> AudiencePlanner.Offered? {
            let owner = [ana, ben].first { $0.id == account }!
            guard let dk = owner.devices[device] else { return nil }
            // Ben's only window starts 20 minutes ahead of the sender's clock.
            let start = account == ben.id ? now + 20 * minute : now - 5
            let p = try! SignedPrekey(signing: try! Prekey(accountID: account, deviceID: device, listVersion: 1, prekeyPub: PrekeyPrivate().publicKey, notBefore: start), with: dk)
            return .init(dormant: false, prekeys: [p])
        }
        guard case .success(let plan) = AudiencePlanner.plan(
            members: [ana.id, ben.id], ownAccount: ana.id, trust: { trust[$0] }, offered: offered, nowMs: now,
            aheadAllowanceMs: MessagesRules.prekeyClockAllowanceMs
        ) else { Issue.record("no audience"); return }
        #expect(plan.waiting == [ben.id])
        #expect(!plan.targets.contains { $0.account == ben.id })
    }

    /// Someone with only dormant devices is named, so a chat of two can wait; one live device is
    /// enough not to be.
    @Test(arguments: [true, false]) func aMemberWithOnlyDormantDevicesIsNamed(hasLiveDevice: Bool) throws {
        let ana = TestAccount(1)
        var ben = TestAccount(2)
        let old = ben.firstDevice
        ben.publish(adding: [id(0x22)])
        let trust: [ID16: ContactTrust] = [ana.id: try ContactTrust(firstContact: ana.head), ben.id: try ContactTrust(firstContact: ben.head)]
        func offered(_ account: ID16, _ device: ID16) -> AudiencePlanner.Offered? {
            let owner = [ana, ben].first { $0.id == account }!
            guard let dk = owner.devices[device] else { return nil }
            let version = owner.head.list.version
            let p = try! SignedPrekey(signing: try! Prekey(accountID: account, deviceID: device, listVersion: version, prekeyPub: PrekeyPrivate().publicKey, notBefore: now - 5), with: dk)
            return .init(dormant: account == ben.id && (device == old || !hasLiveDevice), prekeys: [p])
        }
        guard case .success(let plan) = AudiencePlanner.plan(
            members: [ana.id, ben.id], ownAccount: ana.id, trust: { trust[$0] }, offered: offered, nowMs: now
        ) else { Issue.record("no audience"); return }
        #expect(plan.away == (hasLiveDevice ? [] : [ben.id]))
        #expect(plan.waiting.isEmpty)
        #expect(plan.targets.contains { $0.account == ben.id } == hasLiveDevice)
    }

    @Test func audienceExcludesChangedAccountsAndSkipsDormantDevices() throws {
        var ana = TestAccount(1), ben = TestAccount(2), cat = TestAccount(3)
        let benPhone = ben.firstDevice
        ben.publish(adding: [id(0x22)])
        var trust: [ID16: ContactTrust] = [ana.id: try ContactTrust(firstContact: ana.head), ben.id: try ContactTrust(firstContact: ben.head), cat.id: try ContactTrust(firstContact: cat.head)]
        func offered(_ account: ID16, _ device: ID16) -> AudiencePlanner.Offered? {
            let owner = [ana, ben, cat].first { $0.id == account }!
            guard let dk = owner.devices[device] else { return nil }
            let p = try! SignedPrekey(signing: try! Prekey(accountID: account, deviceID: device, listVersion: 1, prekeyPub: PrekeyPrivate().publicKey, notBefore: now - 5), with: dk)
            return .init(dormant: device == id(0x22), prekeys: [p])
        }
        let members = [cat.id, ben.id, ana.id]
        guard case .success(let all) = AudiencePlanner.plan(members: members, ownAccount: ana.id, trust: { trust[$0] }, offered: offered, nowMs: now)
        else { Issue.record("no audience"); return }
        #expect(all.targets.map(\.device) == [ana.firstDevice, benPhone, cat.firstDevice] && all.excluded.isEmpty)
        // Cat replaces her key: excluded until Accept. A deleted account is never sealed to.
        _ = trust[cat.id]!.offer([cat.replaceKey(newDevice: id(0x77))], source: .queueRow(q: 1))
        trust[ben.id]!.markDeleted()
        guard case .success(let some) = AudiencePlanner.plan(members: members, ownAccount: ana.id, trust: { trust[$0] }, offered: offered, nowMs: now)
        else { Issue.record("no audience"); return }
        #expect(some.targets.map(\.account) == [ana.id] && some.excluded == [cat.id])
        #expect(AudiencePlanner.plan(members: members + [id(9)], ownAccount: ana.id, trust: { trust[$0] }, offered: offered, nowMs: now) == .failure(.needList(id(9))))

        #expect(ResendRules.request(attempts: 0, lastAttemptMs: nil, firstFailureMs: now, nowMs: now) == .send)
        #expect(ResendRules.request(attempts: 1, lastAttemptMs: now, firstFailureMs: now, nowMs: now + 1) == .wait(untilMs: now + 86_400_000))
        #expect(ResendRules.request(attempts: 3, lastAttemptMs: now, firstFailureMs: now, nowMs: now + 2 * 86_400_000) == .giveUp)
        #expect(ResendRules.request(attempts: 1, lastAttemptMs: now, firstFailureMs: now, nowMs: now + 7 * 86_400_000) == .giveUp)
        let a = trust[ana.id]!
        func may(_ device: ID16, _ t: ContactTrust, answers: Int = 0, gone: Bool = false, at: UInt64? = nil) -> Bool {
            ResendRules.mayAnswer(requesterDevice: device, requester: t, audience: [ana.firstDevice], sentAtMs: now, nowMs: at ?? now, unsentOrDeleted: gone, answersSoFar: answers)
        }
        #expect(may(ana.firstDevice, a))
        #expect(!may(id(0x55), a) && !may(ana.firstDevice, a, answers: 3) && !may(ana.firstDevice, a, gone: true))
        #expect(!may(ana.firstDevice, a, at: now + 7 * 86_400_000 + 1) && !may(cat.firstDevice, trust[cat.id]!))
    }
}
