import Foundation
@testable import MessagesCore
import Testing

/// A friend whose key changes twice, and two servers' lies about her: the same key with other
/// devices, and another key, both leaving her chain after version 2.
private struct Story: Sendable {
    let lists: [SignedDeviceList]
    let main: [SignedDeviceList], devicesFork: [SignedDeviceList], keyFork: [SignedDeviceList]
    let foreign = AccountKey().publicKey
    let signed: CheckedSignatures

    init() {
        var ana = TestAccount(1, device: id(0x11))
        var main = [ana.head]
        main.append(ana.publish(adding: [id(0x12)]))
        var devices = ana, other = ana
        main.append(ana.replaceKey(newDevice: id(0x13)))
        main.append(ana.publish(adding: [id(0x14)]))
        main.append(ana.replaceKey(newDevice: id(0x15)))
        self.main = main
        devicesFork = Array(main[..<2]) + [devices.publish(adding: [id(0x21)]), devices.publish(adding: [id(0x22)])]
        keyFork = Array(main[..<2]) + [other.replaceKey(newDevice: id(0x31))]
        lists = main + devicesFork[2...] + keyFork[2...]
        signed = CheckedSignatures(lists)
    }

    var keys: [Bytes32] { [main[0], main[2], main[4], keyFork[2]].map(\.list.accountKey) + [foreign] }
    var chains: [[SignedDeviceList]] { [main, Array(main[..<4]), Array(main[..<2]), devicesFork, keyFork] }

    var entries: [TrustEntry?] {
        [nil] + keys.flatMap { key in TrustMark.allCases.map { TrustEntry(key, $0) } } + [TrustEntry(key: "no key", mark: .checked)]
    }

    func evidence() -> [TrustEvidence] {
        [TrustEvidence(), TrustEvidence(between: .refused, full: .refused)]
            + chains.map { TrustEvidence(between: .lists($0), full: .lists($0)) }
            + [TrustEvidence(between: .lists(main.reversed()), full: .lists(main.reversed()))]
    }

    func events() -> [TrustEvent] {
        var out: [TrustEvent] = [.look, .deleted(nil), .deleted(main[3]), .earlierLists(main), .earlierLists(Array(main[..<1]))]
        for list in lists {
            out += [.accept(shown: list.listHash), .add(list, evidence: TrustEvidence(between: .refused, full: .lists(main)))]
            for e in evidence() {
                out.append(.list(list, source: .queueRow(q: 40 + list.list.version), evidence: e))
                out.append(.list(list, source: .outOfBand(nowMs: 9), evidence: e))
            }
        }
        for e in evidence() { out.append(.record(evidence: e)) }
        for key in keys {
            out.append(.code(key: key, list: nil, shown: nil, isKept: false, evidence: TrustEvidence()))
            for list in lists where list.list.accountKey == key {
                out.append(.code(key: key, list: list, shown: list.listHash, isKept: false, evidence: TrustEvidence()))
            }
            for full in [FetchedLists.refused, .lists(main), .lists(keyFork)] {
                out.append(.code(key: key, list: nil, shown: nil, isKept: true, evidence: TrustEvidence(full: full)))
            }
        }
        out.append(.code(key: keys[0], list: main[0], shown: nil, isKept: true, evidence: TrustEvidence()))
        return out
    }
}

/// What tells two pins apart for the rule; the places of removals and device keys do not.
private struct Shape: Hashable {
    var state: KeyState?, first, head, candidate: Bytes32?
    var length: Int, earlier: Int
    var isDevices, friend, pin, deleted: Bool

    init(_ t: ContactTrust?) {
        state = t?.state
        first = t?.chain.first?.listHash
        head = t?.head.listHash
        candidate = t?.candidate?.head.listHash
        length = t?.candidate?.chain.count ?? 0
        earlier = t?.history.count ?? 0
        isDevices = t?.candidate?.prompt == .devicesChanged
        friend = t?.candidate?.wasVerified ?? false
        pin = t?.candidate?.pinWasVerified ?? false
        deleted = t?.deleted ?? false
    }
}

private struct Step {
    let row: String
    let pin: ContactTrust?
    let decision: TrustDecision
}

/// The rule of docs/research/messages-trust-serial.md §3, over every state it can reach from
/// nothing, with every event and every entry, against the statements of §3.5.
@Suite struct TrustRuleTests {
    private static let story = Story()
    private var story: Story { Self.story }

    private func decide(_ pin: ContactTrust?, _ event: TrustEvent, _ entry: TrustEntry?, shares: Bool = true) -> TrustDecision {
        try! TrustRule.decide(
            pin: pin, event: event, context: TrustContext(nowMs: 9, signed: story.signed, entry: { entry }, sharesActiveChat: { shares })
        )
    }

    /// Every pin the rule can make, until no new shape appears.
    private func reachable() -> [ContactTrust?] {
        var pins: [ContactTrust?] = [nil], seen: Set<Shape> = [Shape(nil)], next = 0
        // Pins an earlier build stored: held without a candidate, and held for a friend nobody checked.
        var bare = try! ContactTrust(firstContact: story.main[0])
        bare.holdAsChanged()
        var unchecked = try! ContactTrust(firstContact: story.main[1])
        _ = unchecked.offer([story.main[2]], source: .outOfBand(nowMs: 1))
        var fork = try! ContactTrust(firstContact: story.main[1])
        _ = fork.offer([story.main[2]], source: .outOfBand(nowMs: 1))
        fork.accept(verified: false)
        _ = fork.offerServerChain(story.devicesFork, source: .outOfBand(nowMs: 1))
        var devices = try! ContactTrust(storedChain: Array(story.devicesFork[..<3]), state: .tofu, removed: [])
        _ = devices.offerServerChain(story.devicesFork, source: .outOfBand(nowMs: 1))
        for t in [bare, unchecked, fork, devices] where seen.insert(Shape(t)).inserted { pins.append(t) }
        let events = story.events(), entries = story.entries
        while next < pins.count {
            let pin = pins[next]
            next += 1
            for event in events {
                for entry in entries {
                    let after = decide(pin, event, entry).pin
                    if seen.insert(Shape(after)).inserted { pins.append(after) }
                }
            }
        }
        return pins
    }

    private static func isTrusted(_ t: ContactTrust?) -> Bool { t.map { $0.state != .changed } ?? false }

    @Test func everyStateEventAndEntryKeepsTheStatements() async {
        let pins = reachable(), events = story.events(), entries = story.entries
        var rows = Set<String>(), broken = [String: Int](), combinations = 0
        func check(_ holds: Bool, _ statement: String, _ row: String) {
            if !holds { broken["\(statement) at \(row)", default: 0] += 1 }
        }
        for before in pins {
            // A held pin without its candidate is read as held for review.
            var normal = before
            if normal?.state == .changed, normal?.candidate == nil { normal?.holdForReview(source: .outOfBand(nowMs: 9)) }
            for event in events {
                for entry in entries {
                    combinations += 1
                    let d = decide(before, event, entry)
                    let after = d.pin
                    rows.insert(d.row)
                    let (personKey, isPerson): (Bytes32?, Bool) = switch event {
                    case .accept(let shown): (normal?.candidate.flatMap { $0.head.listHash == shown ? $0.head.list.accountKey : nil }, true)
                    case .code(let key, _, _, _, _): (key, true)
                    default: (nil, false)
                    }
                    if d.need != nil {
                        check(after == before || after == normal, "a request changes nothing", d.row)
                        check(d.choice == nil && d.notice == nil, "a request says nothing", d.row)
                        continue
                    }
                    // 1. A checked friend's new key is trusted only by a person's act.
                    if let after, Self.isTrusted(after), after.pinnedKey != normal?.pinnedKey || normal?.state == .changed {
                        let wasChecked = normal?.state == .verified || normal?.candidate?.wasVerified == true || entry?.mark == .checked
                        let named = entry.map { $0.names(after.pinnedKey) && $0.mark != .auto } ?? false
                        if wasChecked, after.pinnedKey != normal?.pinnedKey {
                            let isDeletedFirst = if case .deleted = event { true } else { false }
                            check(personKey == after.pinnedKey || named || isDeletedFirst, "1", d.row)
                        }
                        // 6, 7. What ends a hold.
                        if let held = normal?.candidate {
                            let isLook = event == .look && !held.wasVerified && entry?.mark != .checked
                            check(personKey == held.head.list.accountKey || named || isLook, "6", d.row)
                            if held.prompt == .devicesChanged {
                                let isAccept = if case .accept = event { true } else { false }
                                check(isAccept || isLook, "7", d.row)
                            }
                        }
                    }
                    // 2. A check ends only by a hold, or by a key a person accepted elsewhere.
                    if normal?.state == .verified, after?.state == .tofu {
                        check(entry.map { $0.names(after!.pinnedKey) && $0.mark == .accepted } ?? false, "2", d.row)
                    }
                    check(normal == nil || after != nil, "a pin never goes", d.row)
                    // 3. A check starts only from a matched code, the record, or a hold that kept it.
                    if after?.state == .verified, !(normal?.state == .verified && normal?.pinnedKey == after?.pinnedKey) {
                        let byCode = if case .code(let key, _, _, _, _) = event { key == after?.pinnedKey } else { false }
                        check(
                            byCode || entry == TrustEntry(after!.pinnedKey, .checked)
                                || (normal?.candidate?.pinWasVerified == true && normal?.pinnedKey == after?.pinnedKey),
                            "3", d.row
                        )
                    }
                    if after?.candidate?.pinWasVerified == true, normal?.candidate?.pinWasVerified != true {
                        let byCode = if case .code(let key, _, _, _, _) = event { key == after?.pinnedKey } else { false }
                        check(normal?.state == .verified || byCode || entry == TrustEntry(after!.pinnedKey, .checked), "3 (hold)", d.row)
                    }
                    // 4. What is taken by itself never says checked, nor replaces what does.
                    if let choice = d.choice {
                        if choice.mark == .auto {
                            check(entry?.mark != .checked && choice.applied(to: entry)?.mark == .auto && after?.state == .tofu, "4", d.row)
                        }
                        check(choice.applied(to: entry) != entry, "a choice says something new", d.row)
                        check(isPerson || choice.mark == .auto || choice.isRepair, "a person's mark comes from a person", d.row)
                        if entry?.mark == .checked, choice.applied(to: entry)?.mark != .checked {
                            if case .accept = event {} else { check(false, "the record's mark never goes", d.row) }
                        }
                    }
                    if normal?.deleted == true { check(after?.deleted == true, "deleted stays", d.row) }
                    // 5. The same again changes nothing more.
                    let settled = d.choice.map { $0.applied(to: entry) } ?? entry
                    let again = decide(after, event, settled)
                    if case .earlierLists = event {} else {
                        check(again.need == nil || !Self.isTrusted(after), "5 (asks again)", d.row)
                        if again.need == nil { check(again.pin == after && again.notice == nil && again.choice == nil, "5", d.row) }
                    }
                }
            }
        }
        #expect(broken.isEmpty, "\(broken.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)" }.joined(separator: "\n"))")
        // 8. Every row decides somewhere, and nothing falls outside them.
        let all = ["L1", "L2", "L3", "L4", "L5", "L6", "L7", "L8", "L9", "L10", "L11", "L12", "L13", "L14", "L15", "L16", "L17", "L18"]
            + ["R1", "R2", "R3", "R4", "R5", "R6", "R7", "R8", "R9", "R9n", "R10", "R11", "R12", "R13", "R14", "R15", "R16"]
            + ["P1", "P2", "P3", "P4", "P5", "P6", "P7", "P8", "P9", "P12", "P14", "P15", "P16", "P17", "S1", "S2", "S3", "S4", "fetch"]
        #expect(rows.symmetricDifference(all).isEmpty, "\(rows.symmetricDifference(all).sorted())")
        print("trust rule: \(pins.count) pins, \(combinations) combinations")
    }
}
