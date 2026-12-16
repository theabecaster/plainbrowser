import BrowserCore
import Foundation

/// When a card's record is over, and what the notification extension cleans (privacy policy:
/// the words, name and picture are deleted after the countdown ends, the next time Plain or the
/// extension runs; owner, 2026-12-15, countdown-card-closed).
public extension CountdownRecordContent {
    /// The end a countdown's card keeps, server ms: zero, then the 15 minutes of "Now".
    static func overServerMs(endServerMs: UInt64) -> UInt64 {
        endServerMs &+ UInt64(FixedChoices.messagesCountdownSettle) &* 1_000
    }

    /// The moment this record is over, server ms. A record with no end of its own (written before
    /// ends were kept) is over at its card's longest life.
    var effectiveOverServerMs: UInt64 {
        overServerMs ?? startServerMs &+ UInt64(FixedChoices.messagesCountdownCardLife) &* 1_000
    }

    /// Over on this phone's clock, with the record's own server offset (the one its card uses).
    func isOver(wallNowMs: UInt64) -> Bool {
        let serverNow = Int64(clamping: wallNowMs) &+ serverMinusWallMs
        return serverNow >= Int64(clamping: effectiveOverServerMs)
    }
}

/// What the extension does to the records of its account at a push: removes those that are over,
/// cancelled or replaced, and counts a +5 into the end it extends. Pure: the caller runs it inside
/// its one hold, after adding the new countdown's record.
public enum CountdownRecordCleaning {
    /// What the push says about the account's countdowns.
    public struct Push: Sendable, Equatable {
        /// A new countdown: `key`, from `senderID`, started at `startServerMs`, in `conversationID`.
        public var newCountdown: (key: String, senderID: String, startServerMs: UInt64, endServerMs: UInt64, conversationID: String)?
        /// A cancel of `key` in `conversationID`.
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

    /// Changes `records` of `accountTag` only. `marked`: the extension's cancel and replace marks
    /// for the account. Returns whether anything changed; `rev` moves once per changed record.
    @discardableResult
    public static func apply(
        to records: inout [String: CountdownRecordContent], rev: inout Int,
        accountTag: String, push: Push, marked: Set<String>, wallNowMs: UInt64
    ) -> Bool {
        var changed = false
        // The new countdown's record (added just before, or Plain's): a replaced countdown's
        // record becomes its stand-in, as Plain's own for a pushed card that waits for its server
        // to move it (`recordFold`; fix-countdown-after-zero): the card keeps words through the
        // move, whichever of the move and this push lands first.
        let standIn: CountdownRecordContent? = push.newCountdown.flatMap { new in
            records[new.key].flatMap { $0.accountTag == accountTag && $0.key == new.key ? $0 : nil }
        }
        for (key, record) in records where record.accountTag == accountTag {
            if let new = push.newCountdown, let standIn, key != new.key, replaced(record, by: new),
               !record.isOver(wallNowMs: wallNowMs) {
                var moved = standIn
                moved.shownEndServerMs = new.endServerMs
                guard moved != record else { continue }
                rev += 1
                moved.rev = rev
                records[key] = moved
                changed = true
                continue
            }
            if removes(record, push: push, marked: marked, wallNowMs: wallNowMs) {
                records[key] = nil
                changed = true
                continue
            }
            if let extend = push.extend, extend.key == key, !record.extendSeqs.contains(extend.seq), let over = record.overServerMs {
                var moved = record
                moved.extendSeqs.append(extend.seq)
                moved.overServerMs = over &+ UInt64(FixedChoices.messagesCountdownExtendStep) &* 1_000
                rev += 1
                moved.rev = rev
                records[key] = moved
                changed = true
            }
        }
        return changed
    }

    /// Whether the record goes: over, marked, cancelled, or replaced by a newer countdown of its
    /// own sender in its chat.
    static func removes(
        _ record: CountdownRecordContent, push: Push, marked: Set<String>, wallNowMs: UInt64
    ) -> Bool {
        if record.isOver(wallNowMs: wallNowMs) || marked.contains(record.key) { return true }
        if let cancel = push.cancel, cancel.key == record.key, cancel.conversationID == record.conversationID { return true }
        if let new = push.newCountdown, replaced(record, by: new) { return true }
        return false
    }

    /// A newer countdown of the record's own sender in its chat (started at or after it) takes
    /// it over: replaced, cancelled or past zero alike (fix-countdown-after-zero).
    static func replaced(
        _ record: CountdownRecordContent,
        by new: (key: String, senderID: String, startServerMs: UInt64, endServerMs: UInt64, conversationID: String)
    ) -> Bool {
        new.key != record.key && new.conversationID == record.conversationID
            && record.senderID.map { $0.lowercased() == new.senderID.lowercased() } == true
            && record.startServerMs <= new.startServerMs
    }
}
