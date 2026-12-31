import Foundation
@testable import Messages
@testable import MessagesCore
import Synchronization
import Testing

/// A group whose rows, lists and deletions come in every order ends the same way: what may be read
/// is there, what was deleted is in no file, and nothing waits (messages-storage.md S6.6a).
/// `PLAIN_SLOW_TESTS=1` walks every order; without it a chosen few.
@Suite struct WaitingGroupWalkTests {
    enum Step: String, Sendable, CaseIterable {
        /// The friend puts the account in; gives the group a name and says `first`; takes the
        /// account out; puts it in again; says `later`.
        case invited, said, removed, readmitted, saidLater
        /// The friend's list names the phone they speak from. The server's commits can be read.
        case list, readable
        case deletedHere, deletedElsewhere
    }

    enum Fault: String, Sendable, CaseIterable { case noNetwork, fullDisk, newQueue }

    struct Order: Sendable, CustomStringConvertible {
        var steps: [Step]
        /// The rows of `removed` and `readmitted` never come.
        var losesCommits = false
        var fault: (at: Int, Fault)?

        var description: String {
            steps.map(\.rawValue).joined(separator: " ") + (losesCommits ? " [commit rows lost]" : "")
                + (fault.map { " [\($0.1.rawValue) at \(steps[$0.at].rawValue)]" } ?? "")
        }
    }

    /// `rows` in their own order, each of `free` at every place between.
    static func merges(_ rows: [Step], _ free: [Step]) -> [[Step]] {
        free.reduce([rows]) { all, step in
            all.flatMap { order in (0...order.count).map { i in Array(order[..<i]) + [step] + order[i...] } }
        }.filter { order in
            guard let gone = order.firstIndex(of: .deletedElsewhere), let invited = order.firstIndex(of: .invited) else { return true }
            return gone > invited
        }
    }

    static let all: [Order] = {
        let rows: [Step] = [.invited, .said, .removed, .readmitted, .saidLater]
        var out: [Order] = []
        for gone in [Step.deletedHere, .deletedElsewhere] {
            for steps in merges(rows, [.list, .readable, gone]) {
                out += [Order(steps: steps), Order(steps: steps, losesCommits: true)]
            }
            out += merges([.invited, .said, .removed], [.list, .readable, gone]).map { Order(steps: $0) }
        }
        out += merges([.invited, .said, .saidLater], [.list, .readable, .deletedHere, .deletedElsewhere]).map { Order(steps: $0) }
        for rows in [[Step.invited, .said, .saidLater], [.said, .invited, .saidLater]] {
            for steps in merges(rows, [.list, .readable]) {
                out.append(Order(steps: steps))
                for at in steps.indices { out += Fault.allCases.map { Order(steps: steps, fault: (at, $0)) } }
            }
        }
        return out
    }()

    static let chosen: [Order] = [
        Order(steps: [.deletedHere, .list, .invited, .deletedElsewhere, .readable, .said, .saidLater]),
        Order(steps: [.invited, .said, .deletedElsewhere, .list, .readable, .removed]),
        Order(steps: [.invited, .said, .readable, .deletedHere, .list, .removed]),
        Order(steps: [.readable, .invited, .deletedHere, .said, .removed, .list]),
        Order(steps: [.list, .invited, .said, .readable, .saidLater]),
        Order(steps: [.deletedHere, .readable, .list, .invited, .said, .removed, .readmitted, .saidLater], losesCommits: true),
        Order(steps: [.deletedHere, .list, .invited, .said, .removed, .readmitted, .readable, .saidLater]),
    ] + stride(from: 0, to: all.count, by: 41).map { all[$0] }

    @Test func everyOrderIsWalked() { #expect(Self.all.count == 2712) }

    @Test(.timeLimit(.minutes(ProcessInfo.processInfo.environment["PLAIN_SLOW_TESTS"] == "1" ? 20 : 3)))
    func inEveryOrderOnlyWhatMayBeReadIsThere() async throws {
        let orders = ProcessInfo.processInfo.environment["PLAIN_SLOW_TESTS"] == "1" ? Self.all : Self.chosen
        let next = Mutex(0), wrong = Mutex<[(what: String, order: String)]>([])
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<6 {
                group.addTask {
                    let phone = try await WaitingPhone.make()
                    while true {
                        let i = next.withLock { n in
                            defer { n += 1 }
                            return n
                        }
                        guard i < orders.count else { break }
                        let found = try await Self.walk(orders[i], on: phone)
                        if !found.isEmpty { wrong.withLock { $0 += found.map { ($0, "\(orders[i])") } } }
                    }
                    await phone.stop()
                }
            }
            try await group.waitForAll()
        }
        let found = wrong.withLock { $0 }
        for (what, all) in Dictionary(grouping: found, by: \.what).sorted(by: { $0.key < $1.key }) {
            let shortest = all.map(\.order).min { ($0.count, $0) < ($1.count, $1) } ?? ""
            Issue.record("\(what): \(all.count) of \(orders.count) orders, such as: \(shortest)")
        }
    }

    /// What is not as it should be, in words that are the same for every order.
    private static func walk(_ order: Order, on phone: WaitingPhone) async throws -> [String] {
        var group = try await WaitingGroup(phone, isReadable: false)
        let tag = String(group.text.prefix(13))
        let name = "name\(tag)", first = "firstword\(tag)", later = "laterword\(tag)"
        var wrong = Set<String>()
        /// Every row given so far, for a queue that gives them again.
        var given: [[String: any Sendable]] = []
        /// The places of the words, of the deletion, and of the last time the account was put in.
        var firstAt: UInt64?, laterAt: UInt64?, addedAt: UInt64 = 2, gone: UInt64 = 0
        var reached: UInt64 = 0

        for (i, step) in order.steps.enumerated() {
            var rows: [[String: any Sendable]] = []
            switch step {
            case .invited: rows = [group.invitation]
            case .said:
                rows = [try group.named(name), try group.said(first)]
                firstAt = group.seq
            case .removed, .readmitted:
                let row = try await group.change(step == .removed ? .remove : .add)
                if step == .readmitted { addedAt = group.seq }
                if !order.losesCommits { rows = [row] }
            case .saidLater:
                rows = [try group.said(later)]
                laterAt = group.seq
            case .list: rows = [await group.listRow()]
            case .readable: await phone.server.setReadable(true, group.id)
            case .deletedHere:
                if let state = try await group.state(), state != .deleted {
                    try await phone.engine.deleteConversation(conversationID: group.text)
                    gone = max(gone, reached)
                }
            case .deletedElsewhere:
                let through = group.seq
                if let row = try await group.deletedElsewhere(through: through) { rows = [row] }
                gone = max(gone, through)
            }
            given += rows
            let fault = order.fault.flatMap { $0.at == i ? $0.1 : nil }
            if fault == .newQueue {
                await phone.beginQueueAnew()
                rows = given
            }
            for row in rows { await phone.give(row) }
            switch fault {
            case .noNetwork:
                await phone.server.setOffline(true)
                _ = await phone.engine.drainQueue()
                await phone.server.setOffline(false)
            case .fullDisk:
                let tables = ["conversation", "message", "held_envelope", "held_commit", "contact"]
                for table in tables { try await phone.me.failWrites(.insert, on: table) }
                _ = await phone.engine.drainQueue()
                for table in tables { try await phone.me.healWrites(.insert, on: table) }
            case .newQueue, nil: break
            }
            if !(await phone.engine.drainQueue()) { wrong.insert("the queue stops") }
            reached = max(reached, rows.compactMap { $0["seq"] as? UInt64 }.max() ?? 0)
            for (word, at) in [(name, firstAt.map { $0 - 1 }), (first, firstAt), (later, laterAt)] {
                guard let at, at <= gone, wrong.count < 4 else { continue }
                if !(await phone.isGone(word, within: 1)) { wrong.insert("a deleted word is in a file") }
            }
        }
        // As at the next connect.
        await phone.engine.resumeHeld(from: nil)
        if !(await phone.engine.drainQueue()) { wrong.insert("the queue stops") }

        let readable = [(first, firstAt), (later, laterAt)].filter { $0.1 ?? 0 > gone }.map(\.0)
        let said = await group.said()
        if !Set(readable).isSubset(of: said) { wrong.insert("a word that may be read is missing") }
        if !Set(said).isSubset(of: readable) { wrong.insert("a word that may not be read shows") }
        if said.count > Set(said).count { wrong.insert("a word shows twice") }
        let wasRemoved = order.steps.contains(.removed)
        let title = try await group.title()
        // A deleted group takes no name until something is said in it, so one given right after the
        // deletion is not kept either.
        let named = !wasRemoved && gone == 0
        if title != (named ? name : nil) { wrong.insert(named ? "the name is missing" : "a name that was taken away shows") }
        let waiting = try await group.waiting()
        if waiting != (0, 0) { wrong.insert("something waits") }
        let failures = try await group.failures()
        if !failures.isEmpty { wrong.insert("a failure line \(failures)") }
        let state = try await group.state()
        let comesAfter = gone == 0 || !readable.isEmpty
        if group.hasMe {
            let open = comesAfter || addedAt > gone
            if (state == .active) != open { wrong.insert(open ? "the group is not in the list" : "a deleted group is in the list") }
        } else if comesAfter {
            if state != .left { wrong.insert("a group the account is out of is not left: \(String(describing: state))") }
        } else if state == .active || state == .request {
            wrong.insert("a group the account is out of is open")
        }
        return Array(wrong)
    }
}
