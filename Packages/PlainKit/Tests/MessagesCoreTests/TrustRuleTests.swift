import Foundation
@testable import MessagesCore
import Testing

/// A friend whose key changes twice, and two servers' lies about her: the same key with other
/// devices, and another key, both leaving her chain after version 2.
private struct Story: Sendable {
    let lists: [SignedDeviceList]
    let main: [SignedDeviceList], devicesFork: [SignedDeviceList], keyFork: [SignedDeviceList]
    let sameKeyThird: SignedDeviceList
    let foreign = AccountKey().publicKey
    let signed: CheckedSignatures
    private let names: [Bytes32: String]

    /// `full`: also a list more under the second key, which makes far more pins.
    init(full: Bool) {
        var ana = TestAccount(1, device: id(0x11))
        var main = [ana.head]
        main.append(ana.publish(adding: [id(0x12)]))
        var devices = ana, other = ana, third = ana
        sameKeyThird = third.publish(adding: [id(0x23)])
        main.append(ana.replaceKey(newDevice: id(0x13)))
        if full { main.append(ana.publish(adding: [id(0x14)])) }
        main.append(ana.replaceKey(newDevice: id(0x15)))
        self.main = main
        devicesFork = Array(main[..<2]) + [devices.publish(adding: [id(0x21)]), devices.publish(adding: [id(0x22)])]
        keyFork = Array(main[..<2]) + [other.replaceKey(newDevice: id(0x31))]
        lists = main + devicesFork[2...] + keyFork[2...] + [sameKeyThird]
        signed = CheckedSignatures(lists)
        let names = main.map { "m\($0.list.version)" } + ["d3", "d4", "k3", "s3"]
        self.names = Dictionary(uniqueKeysWithValues: zip(lists.map(\.listHash), names))
    }

    var keys: [Bytes32] { [main[0], main[2], main[main.count - 1], keyFork[2]].map(\.list.accountKey) + [foreign] }
    var chains: [[SignedDeviceList]] { [main, Array(main.dropLast()), Array(main[..<2]), devicesFork, keyFork] }

    var entries: [TrustEntry?] {
        [nil] + keys.flatMap { key in TrustMark.allCases.map { TrustEntry(key, $0) } } + [TrustEntry(key: "no key", mark: .checked)]
    }

    /// `list`: the chains that hold it, and one that does not (a server that contradicts itself).
    func evidence(for list: SignedDeviceList? = nil) -> [TrustEvidence] {
        var shown = chains
        if let list { shown = chains.filter { $0.contains(list) } + chains.filter { !$0.contains(list) }.prefix(1) }
        return [TrustEvidence(), TrustEvidence(between: .refused, full: .refused)]
            + (shown + [main.reversed()]).map { TrustEvidence(between: .lists($0), full: .lists($0)) }
    }

    /// The server showed a list and a chain that does not hold it.
    func contradicts(_ event: TrustEvent) -> Bool {
        guard case .list(let list, _, let evidence) = event, case .lists(let full) = evidence.full else { return false }
        return !full.contains(list)
    }

    private func name(_ list: SignedDeviceList) -> String { names[list.listHash] ?? "?" }

    private func name(_ pin: ContactTrust?) -> String {
        guard let pin else { return "none" }
        let waits = pin.candidate.map { " waits \($0.chain.map(name)) \($0.prompt) friend \($0.wasVerified) pin \($0.pinWasVerified)" } ?? ""
        return "\(pin.state) \((pin.history + pin.chain).map(name))\(waits)"
    }

    private func name(_ lists: FetchedLists) -> String {
        if case .lists(let l) = lists { l.map(name).joined(separator: ",") } else { "\(lists)" }
    }

    /// One combination in words, for a failure.
    func tell(_ pin: ContactTrust?, _ event: TrustEvent, _ entry: TrustEntry?, _ again: TrustDecision?) -> String {
        let what: String = switch event {
        case .list(let l, let source, let e): "list \(name(l)) \(source) full \(name(e.full))"
        case .record(let e): "record full \(name(e.full))"
        case .accept(let shown): "accept \(lists.first { $0.listHash == shown }.map(name) ?? "?")"
        case .code(let key, let l, _, let kept, let e): "code K\(keys.firstIndex(of: key) ?? 9) \(l.map(name) ?? "-") kept \(kept) full \(name(e.full))"
        case .add(let l, _): "add \(name(l))"
        default: "\(event)".prefix(20).description
        }
        let says = entry.map { e in "K\(keys.firstIndex { e.names($0) } ?? 9) \(e.mark)" } ?? "no entry"
        return "\(name(pin)) + \(what) + \(says)" + (again.map { "; again \($0.row) \(name($0.pin))" } ?? "")
    }

    func events() -> [TrustEvent] {
        var out: [TrustEvent] = [.look, .deleted(nil), .deleted(main[3]), .earlierLists(main), .earlierLists(Array(main[..<1]))]
        for list in lists {
            out += [.accept(shown: list.listHash), .add(list, evidence: TrustEvidence(between: .refused, full: .lists(main)))]
            for e in evidence(for: list) {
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

/// The rule of docs/research/messages-trust-serial.md §3, over every state it can reach from
/// nothing, with every event and every entry, against the statements of §3.5.
@Suite struct TrustRuleTests {
    private static let story = Story(full: ProcessInfo.processInfo.environment["PLAIN_SLOW_TESTS"] == "1")
    private var story: Story { Self.story }

    private func decide(_ pin: ContactTrust?, _ event: TrustEvent, _ entry: TrustEntry?, shares: Bool = true) -> TrustDecision {
        try! TrustRule.decide(
            pin: pin, event: event, context: TrustContext(nowMs: 9, signed: story.signed, entry: { entry }, sharesActiveChat: { shares })
        )
    }

    /// Pins an earlier build stored: held without a candidate, and held for a friend nobody checked.
    private var stored: [ContactTrust?] {
        var bare = try! ContactTrust(firstContact: story.main[0])
        bare.holdAsChanged()
        var key = try! ContactTrust(firstContact: story.main[1])
        _ = key.offer([story.main[2]], source: .outOfBand(nowMs: 1))
        var devices = try! ContactTrust(storedChain: story.devicesFork, state: .tofu, removed: [])
        _ = devices.offerServerChain(story.main[..<2] + [story.sameKeyThird], source: .outOfBand(nowMs: 1))
        return [nil, bare, key, devices]
    }

    private static func isTrusted(_ t: ContactTrust?) -> Bool { t.map { $0.state != .changed } ?? false }

    private struct Found: Sendable {
        var rows = Set<String>(), broken = [String: Int](), examples = [String: String](), combinations = 0
        var pins = [Shape: ContactTrust?]()
    }

    /// Every event and entry on one pin.
    private func walk(_ before: ContactTrust?, _ events: [TrustEvent], _ entries: [TrustEntry?]) -> Found {
        var found = Found()
        // A held pin without its candidate is read as held for review.
        var normal = before
        if normal?.state == .changed, normal?.candidate == nil { normal?.holdForReview(source: .outOfBand(nowMs: 9)) }
        for event in events {
            for entry in entries {
                func check(_ holds: Bool, _ statement: String, _ row: String, _ then: TrustDecision? = nil) {
                    guard !holds else { return }
                    let name = "\(statement) at \(row)"
                    found.broken[name, default: 0] += 1
                    if found.examples[name] == nil { found.examples[name] = story.tell(before, event, entry, then) }
                }
                found.combinations += 1
                let d = decide(before, event, entry)
                let after = d.pin
                found.rows.insert(d.row)
                found.pins[Shape(after)] = after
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
                            // A list that brings another key makes it a change of key.
                            let isAccept = if case .accept = event { true } else { false }
                            check(isAccept || isLook || after.pinnedKey != normal?.pinnedKey, "7", d.row)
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
                if case .earlierLists = event {} else if story.contradicts(event) {} else {
                    check(again.need == nil || !Self.isTrusted(after), "5 (asks again)", d.row, again)
                    if again.need == nil { check(again.pin == after && again.notice == nil && again.choice == nil, "5", d.row, again) }
                }
            }
        }
        return found
    }

    @Test func everyStateEventAndEntryKeepsTheStatements() async {
        let events = story.events(), entries = story.entries
        var all = Found()
        var next = stored
        var seen = Set(next.map(Shape.init))
        while !next.isEmpty {
            let found = await withTaskGroup(of: Found.self) { group in
                for pin in next { group.addTask { walk(pin, events, entries) } }
                return await group.reduce(into: [Found]()) { $0.append($1) }
            }
            next = []
            for f in found {
                all.rows.formUnion(f.rows)
                all.broken.merge(f.broken, uniquingKeysWith: +)
                all.examples.merge(f.examples) { a, _ in a }
                all.combinations += f.combinations
                for (shape, pin) in f.pins where seen.insert(shape).inserted { next.append(pin) }
            }
        }
        let broken = all.broken.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value), as \(all.examples[$0.key] ?? "")" }
        #expect(broken.isEmpty, "\(broken.joined(separator: "\n"))")
        // 8. Every row decides somewhere, and nothing falls outside them.
        let rows = ["L1", "L2", "L3", "L4", "L5", "L6", "L7", "L8", "L9", "L10", "L11", "L12", "L13", "L14", "L15", "L16", "L17", "L18"]
            + ["R1", "R2", "R3", "R4", "R5", "R6", "R7", "R8", "R9", "R9n", "R10", "R11", "R12", "R13", "R14", "R15", "R16"]
            + ["P1", "P2", "P3", "P4", "P5", "P6", "P7", "P8", "P9", "P12", "P14", "P15", "P16", "P17", "S1", "S2", "S3", "S4", "fetch"]
        let odd = all.rows.symmetricDifference(rows).sorted()
        #expect(odd.isEmpty, "rows \(odd)")
        print("trust rule: \(seen.count) pins, \(all.combinations) combinations")
    }
}
