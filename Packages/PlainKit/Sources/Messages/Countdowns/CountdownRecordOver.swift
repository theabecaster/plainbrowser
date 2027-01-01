import BrowserCore
import Foundation

/// When a card's record is over. The privacy policy promises that the words, name and picture are
/// deleted after the countdown ends, the next time Plain or the extension runs.
public extension CountdownRecordContent {
    /// Server ms: zero, then the 15 minutes of "Now".
    static func overServerMs(endServerMs: UInt64) -> UInt64 {
        endServerMs &+ UInt64(FixedChoices.messagesCountdownSettle) &* 1_000
    }

    /// Server ms. A record with no end of its own (an older build's) is over at its card's longest
    /// life.
    var effectiveOverServerMs: UInt64 {
        overServerMs ?? startServerMs &+ UInt64(FixedChoices.messagesCountdownCardLife) &* 1_000
    }

    /// On this phone's clock, with the record's own server offset (the one its card uses).
    func isOver(wallNowMs: UInt64) -> Bool {
        let serverNow = Int64(clamping: wallNowMs) &+ serverMinusWallMs
        return serverNow >= Int64(clamping: effectiveOverServerMs)
    }
}

/// What the extension does to its account's records at a push: removes those that are over,
/// cancelled or replaced, and counts a +5 into the end it extends. Pure: the caller runs it inside
/// its one hold, after adding the new countdown's record.
public enum CountdownRecordCleaning {
    public struct Push: Sendable, Equatable {
        public var newCountdown: (key: String, senderID: String, startServerMs: UInt64, endServerMs: UInt64, conversationID: String)?
        public var cancel: (key: String, conversationID: String)?
        /// A +5 of `key`, at row `seq`.
        public var extend: (key: String, seq: UInt64)?

        public init(
            newCountdown: (key: String, senderID: String, startServerMs: UInt64, endServerMs: UInt64, conversationID: String)? = nil,
            cancel: (key: String, conversationID: String)? = nil,
            extend: (key: String, seq: UInt64)? = nil
        ) {
            self.newCountdown = newCountdown
            self.cancel = cancel
            self.extend = extend
        }

        public static func == (a: Push, b: Push) -> Bool {
            a.newCountdown?.key == b.newCountdown?.key && a.newCountdown?.senderID == b.newCountdown?.senderID
                && a.newCountdown?.startServerMs == b.newCountdown?.startServerMs
                && a.newCountdown?.endServerMs == b.newCountdown?.endServerMs
                && a.newCountdown?.conversationID == b.newCountdown?.conversationID
                && a.cancel?.key == b.cancel?.key && a.cancel?.conversationID == b.cancel?.conversationID
                && a.extend?.key == b.extend?.key && a.extend?.seq == b.extend?.seq
        }
    }

    /// Whether anything changed, and the slots made stand-ins (slot to the revision written), so a
    /// late mark of the new record reaches them too.
    public struct Result: Equatable, Sendable {
        public var changed = false
        public var standIns: [String: Int] = [:]
    }

    /// Changes `accountTag`'s records only. `marked`: the extension's cancel and replace marks.
    /// `rev` moves once per changed record.
    @discardableResult
    public static func apply(
        to records: inout [String: CountdownRecordContent], rev: inout Int,
        accountTag: String, push: Push, marked: Set<String>, wallNowMs: UInt64
    ) -> Result {
        var result = Result()
        // A +5 first, on every slot that shows its countdown, so a late one still extends rather
        // than finds the old end passed. At most the three a countdown takes (every fold refuses a
        // fourth, which still arrives as a message). Only the end the record is kept to moves: a
        // stand-in's card is moved by the server.
        if let extend = push.extend {
            for (slot, record) in records where record.accountTag == accountTag && record.key == extend.key
                && !record.extendSeqs.contains(extend.seq) && record.extendSeqs.count < FixedChoices.messagesCountdownMaxExtensions {
                guard let over = record.overServerMs else { continue }
                let step = UInt64(FixedChoices.messagesCountdownExtendStep) &* 1_000
                var moved = record
                moved.extendSeqs.append(extend.seq)
                moved.overServerMs = over &+ step
                rev += 1
                moved.rev = rev
                records[slot] = moved
                result.changed = true
            }
        }
        // A replaced countdown's record becomes a stand-in for the new one, so the card keeps words
        // through the server's move, whichever of the move and this push lands first.
        let standIn: CountdownRecordContent? = push.newCountdown.flatMap { new in
            records[new.key].flatMap { $0.accountTag == accountTag && $0.key == new.key ? $0 : nil }
        }
        for (slot, record) in records where record.accountTag == accountTag {
            if let new = push.newCountdown, let standIn, slot != new.key, replaced(record, by: new),
               !record.isOver(wallNowMs: wallNowMs) {
                var moved = standIn
                moved.shownEndServerMs = new.endServerMs
                guard moved.matchesIgnoringRev(record) == false || moved.overServerMs != record.overServerMs else { continue }
                rev += 1
                moved.rev = rev
                records[slot] = moved
                result.changed = true
                result.standIns[slot] = rev
                continue
            }
            if removes(record, push: push, marked: marked, wallNowMs: wallNowMs) {
                records[slot] = nil
                result.changed = true
            }
        }
        return result
    }

    /// Over, marked, cancelled, or replaced by a newer countdown of its own sender in its chat.
    static func removes(
        _ record: CountdownRecordContent, push: Push, marked: Set<String>, wallNowMs: UInt64
    ) -> Bool {
        if record.isOver(wallNowMs: wallNowMs) || marked.contains(record.key) { return true }
        // A cancel counts only before zero (every fold refuses a later one).
        if let cancel = push.cancel, cancel.key == record.key, cancel.conversationID == record.conversationID,
           beforeZero(record, wallNowMs: wallNowMs) {
            return true
        }
        if let new = push.newCountdown, replaced(record, by: new) { return true }
        return false
    }

    /// Before the record's zero, on its own offset.
    static func beforeZero(_ record: CountdownRecordContent, wallNowMs: UInt64) -> Bool {
        let zero = Int64(clamping: record.effectiveOverServerMs) &- Int64(FixedChoices.messagesCountdownSettle) &* 1_000
        return Int64(clamping: wallNowMs) &+ record.serverMinusWallMs < zero
    }

    /// A newer countdown of the same sender in the chat takes the record over, whether this one was
    /// replaced, cancelled or past zero.
    static func replaced(
        _ record: CountdownRecordContent,
        by new: (key: String, senderID: String, startServerMs: UInt64, endServerMs: UInt64, conversationID: String)
    ) -> Bool {
        new.key != record.key && new.conversationID == record.conversationID
            && record.senderID.map { $0.lowercased() == new.senderID.lowercased() } == true
            && record.startServerMs <= new.startServerMs
    }
}
