import Foundation
import MessagesCore

// Pure local-order derivation and journal-step decisions for countdowns
// (docs/research/chat-timer-plan.md §13.2, §13.7, G11; build/l3b-design-plan.md §4).
// Line-for-line ports of Packages/PlainKit/Tests/CountdownModelTests/Model/
// Derived.swift and Reducer.swift. No I/O, no UIKit, no clocks, and zero log calls (V5).

/// Decision produced by `CountdownOrder.drainDecision` for the head entry of the intake journal
/// (ports `Reducer.swift:159-165, 1490-1555`).
public enum CountdownDrainDecision: Equatable, Hashable, Sendable {
    /// The intake journal has no entry to drain.
    case empty
    /// The head is a `.tap` for the signed-in account and `readLc <= head.lc`, so draining waits
    /// for a queue read started after the tap (`Reducer.swift:160-161`).
    case blockedWaitingForRead
    /// The head is a `.cut` entry; updates `cutLc` to `newCutLc` (`Reducer.swift:1493-1497`).
    case cut(entry: CountdownJournalCut, newCutLc: Int64)
    /// The head is a `.tap` entry; appends `action` to the action log, optionally clears the
    /// local stop (`stopLc`/`stopMark`/`stopRemoveOpen`/`stopEndOpen`), and optionally sets
    /// `rowAnsweredNothing` (`Reducer.swift:1498-1553`).
    case tap(action: CountdownActionRecord, clearStop: Bool, markRowAnsweredNothing: Bool)

    /// True when the journal head is consumed and any existing App Group record should be rewritten
    /// (`Reducer.swift:1554`).
    public var rewritesRecordIfPresent: Bool {
        switch self {
        case .cut, .tap: true
        case .empty, .blockedWaitingForRead: false
        }
    }
}

/// Decision produced by `CountdownOrder.promoteDecision` when a previously unread countdown is
/// now held locally (ports `Reducer.swift:166, 1436-1457`, lead ruling Q2).
public struct CountdownPromoteDecision: Equatable, Hashable, Sendable {
    /// Full action list after clearing `.unread` on every unread action (and marking invalid ones
    /// `.ignored`, never `.refused`).
    public var updatedActions: [CountdownActionRecord]
    /// `lc` values of actions promoted in this step (in list order).
    public var promotedLcs: [Int64]
    /// `lc` values of promoted actions marked `.ignored` because `!answerable`.
    public var ignoredLcs: [Int64]
    /// True when an ignored promoted action owned `stopLc`, so `stopLc`/`stopMark`/`stopRemoveOpen`
    /// and `stopEndOpen` must be cleared.
    public var clearStop: Bool

    public init(
        updatedActions: [CountdownActionRecord] = [],
        promotedLcs: [Int64] = [],
        ignoredLcs: [Int64] = [],
        clearStop: Bool = false
    ) {
        self.updatedActions = updatedActions
        self.promotedLcs = promotedLcs
        self.ignoredLcs = ignoredLcs
        self.clearStop = clearStop
    }
}

/// Decision produced by `CountdownOrder.leaveCutDecision` when the fold holds more leaves than
/// `leavesCut` for the signed-in account (ports `Reducer.swift:156, 1458-1464`, G11).
public struct CountdownLeaveCutDecision: Equatable, Hashable, Sendable {
    /// The `lc` allocated for the `.cut` entry and written to `cutLc`.
    public var cutLc: Int64
    /// Incremented `leavesCut` count (`leavesCut + 1`, matching `Reducer.swift:1459`).
    public var newLeavesCut: Int
    /// Next `nextLc` counter value (`nextLc + 1`, matching `Reducer.swift:1463`).
    public var newNextLc: Int64

    public init(cutLc: Int64, newLeavesCut: Int, newNextLc: Int64) {
        self.cutLc = cutLc
        self.newLeavesCut = newLeavesCut
        self.newNextLc = newNextLc
    }
}

/// Pure countdown order derivations and journal-step decisions (model `Derived.swift`, `Reducer.swift`).
public enum CountdownOrder {
    /// Whether the countdown is not known to have ended: held, running, and either unsampled or
    /// `serverNowMs < fold.endServerMs`.
    /// Port of `World.notEnded(_:_:)` (`Derived.swift:45-50`).
    public static func notEnded(fold: CountdownOrderFold, serverNowMs: UInt64?) -> Bool {
        guard fold.held, fold.state == .running else { return false }
        guard let now = serverNowMs else { return true }
        return now < fold.endServerMs
    }

    /// Derives an action's outcome at read time from its durable delivery state and the stored
    /// fold. An action is `.landed` only when its own self-copy is stored and counted in the fold;
    /// HTTP 200 (`.sent(seq)`) alone leaves it `.pending` (lead ruling Q3).
    /// Port of `World.outcome(_:_:_:)` (`Derived.swift:55-76`).
    public static func outcome(
        action: CountdownActionRecord,
        fold: CountdownOrderFold
    ) -> CountdownActionOutcome {
        if action.sentState != .refused,
           action.sentState != .ignored,
           !action.clientID.isEmpty,
           fold.storedOwnEventClientIDs.contains(action.clientID)
        {
            if fold.countedOwnEventClientIDs.contains(action.clientID) { return .landed }
            return action.postEnd ? .ignored : .droppedLate
        }
        switch action.sentState {
        case .queued, .inFlight:
            return .pending
        case .refused:
            return .refused
        case .dropped:
            return .droppedLate
        case .ignored:
            return .ignored
        case .sent(let seq):
            guard fold.storedEventSeqs.contains(seq) else { return .pending }
            if fold.countedEventSeqs.contains(seq) { return .landed }
            return action.postEnd ? .ignored : .droppedLate
        }
    }

    /// Returns `L`: the highest-`lc` action eligible to determine the effective answer.
    /// Skips `.ignored` actions, pending `postEnd` plain reactions, and `.droppedLate` actions
    /// without a sampled moment strictly before `fold.endServerMs`.
    /// Port of `World.latestAction(_:_:)` (`Derived.swift:78-91`).
    public static func latestAction(
        actions: [CountdownActionRecord],
        fold: CountdownOrderFold
    ) -> CountdownActionRecord? {
        let ordered = actions.sorted { $0.lc < $1.lc }
        return ordered.last { action in
            let actionOutcome = outcome(action: action, fold: fold)
            if actionOutcome == .ignored { return false }
            if action.postEnd && actionOutcome == .pending { return false }
            if actionOutcome == .droppedLate,
               !(action.momentServerMs.map { $0 < fold.endServerMs } ?? false)
            {
                return false
            }
            return true
        }
    }

    /// Derives the effective answer and its provenance (`action`, `fold`, or `none`) under one
    /// rule whether running or ended (§13.2).
    /// Port of `World.effective(_:_:)` (`Derived.swift:95-113`).
    public static func effective(
        actions: [CountdownActionRecord],
        fold: CountdownOrderFold
    ) -> (answer: CountdownJournalAnswer, source: CountdownEffectiveSource) {
        if let latest = latestAction(actions: actions, fold: fold) {
            switch outcome(action: latest, fold: fold) {
            case .pending:
                return (latest.value, .action(lc: latest.lc))
            case .droppedLate:
                if let moment = latest.momentServerMs,
                   moment < fold.endServerMs,
                   !(fold.ownAnswer.map { !$0.fromThisDevice && $0.atServerMs > moment } ?? false)
                {
                    return (latest.value, .action(lc: latest.lc))
                }
            case .landed, .refused, .ignored:
                break
            }
        }
        guard let own = fold.ownAnswer else { return (.none, .none) }
        return (own.answer, .fold(seq: own.seq, fromThisDevice: own.fromThisDevice, lc: own.lc))
    }

    /// Whether a suppression cut (`cutLc`) is absent or lifted by an In/Late answer authored on
    /// this device strictly after `cutLc` (G11).
    /// Port of `World.lifted(_:_:)` (`Derived.swift:115-127`).
    public static func lifted(
        cutLc: Int64?,
        actions: [CountdownActionRecord],
        fold: CountdownOrderFold
    ) -> Bool {
        guard let cut = cutLc else { return true }
        let (answer, source) = effective(actions: actions, fold: fold)
        guard answer.isInOrLate else { return false }
        switch source {
        case .action(let lc):
            return lc > cut
        case .fold(_, let fromThisDevice, let lc):
            return fromThisDevice && (lc.map { $0 > cut } ?? false)
        case .none, .tap:
            return false
        }
    }

    /// Derives the selection shown on every surface (§13.7): the newest unsettled `.tap` in the
    /// intake journal for `key` (without filtering `lost`, per lead ruling Q5); else `.none` on a
    /// suppressed running countdown without a lift; else `effective`.
    /// Port of `World.selection(_:_:)` (`Derived.swift:129-137`).
    public static func selection(
        key: String,
        journal: [CountdownJournalEntry],
        actions: [CountdownActionRecord],
        cutLc: Int64?,
        fold: CountdownOrderFold,
        serverNowMs: UInt64?
    ) -> (answer: CountdownJournalAnswer, source: CountdownEffectiveSource) {
        for entry in journal.sorted(by: { $0.lc < $1.lc }).reversed() {
            if case .tap(let tap) = entry.kind, tap.key == key {
                return (tap.answer, .tap(lc: entry.lc))
            }
        }
        if cutLc != nil,
           !lifted(cutLc: cutLc, actions: actions, fold: fold),
           notEnded(fold: fold, serverNowMs: serverNowMs)
        {
            return (.none, .none)
        }
        return effective(actions: actions, fold: fold)
    }

    /// Whether a local stop holds (`stopLc != nil`, §13.7).
    /// Port of `World.stopActive(_:)` (`Derived.swift:140`).
    public static func stopActive(stopLc: Int64?) -> Bool {
        stopLc != nil
    }

    /// Whether a local stop holds on `CountdownLocalState` (`stopMark` stays in lockstep with
    /// `stopLc != nil`, lead ruling Q8).
    /// Port of `World.stopActive(_:)` (`Derived.swift:140`).
    public static func stopActive(local: CountdownLocalState) -> Bool {
        local.stopLc != nil
    }

    /// Decides whether a leave stored in the fold owes a `.leaveCut` step and computes the
    /// resulting `cutLc`, `leavesCut`, and `nextLc` (G11).
    /// Port of `.leaveCut` guard & step (`Reducer.swift:156, 1458-1464`).
    public static func leaveCutDecision(
        isAccountSignedIn: Bool,
        leavesSeen: Int,
        leavesCut: Int,
        nextLc: Int64
    ) -> CountdownLeaveCutDecision? {
        guard isAccountSignedIn, leavesSeen > leavesCut else { return nil }
        return CountdownLeaveCutDecision(
            cutLc: nextLc,
            newLeavesCut: leavesCut + 1,
            newNextLc: nextLc + 1
        )
    }

    /// Decides whether the head entry of the intake journal can drain now and computes its exact
    /// transition (cut update or drained action, stop clearing, and `rowAnsweredNothing`).
    /// Port of `.drain` gate & `World.drain(_:_:_:)` (`Reducer.swift:159-165, 775, 1490-1555`).
    public static func drainDecision(
        head: CountdownJournalEntry?,
        readLc: Int64,
        isAccountSignedIn: Bool,
        signedIn: Bool,
        fold: CountdownOrderFold,
        answerable: Bool,
        cutLc: Int64?,
        stopLc: Int64?,
        hasOwnDeliveredRow: Bool,
        actionClientID: String = ""
    ) -> CountdownDrainDecision {
        guard let head else { return .empty }
        if case .tap = head.kind, readLc <= head.lc, isAccountSignedIn {
            return .blockedWaitingForRead
        }
        switch head.kind {
        case .cut(let cut):
            let newCutLc = max(cutLc ?? head.lc, head.lc)
            return .cut(entry: cut, newCutLc: newCutLc)
        case .tap(let tap):
            // "A plain reaction after the end" is decided here, after the read to the head, from
            // the tap's own moment: the fold at the tap may have missed a +5 (`Reducer.swift:1508`).
            let postEnd = tap.answer == .none
                && fold.held
                && fold.state == .running
                && (tap.momentServerMs.map { $0 >= fold.endServerMs } ?? false)
            var action = CountdownActionRecord(
                lc: head.lc,
                key: tap.key,
                clientID: actionClientID,
                value: tap.answer,
                momentServerMs: tap.momentServerMs,
                sentState: .queued,
                postEnd: false,
                unread: false,
                fromRow: tap.fromRow
            )
            var clearStop = false
            var markRowAnsweredNothing = false
            if !signedIn || head.lost {
                action.sentState = .ignored
            } else {
                if tap.unread && !fold.held {
                    action.unread = true
                } else if postEnd {
                    action.postEnd = true
                } else {
                    let valid = answerable && (tap.momentServerMs.map { $0 < fold.endServerMs } ?? true)
                    if !valid {
                        action.sentState = .ignored
                        if !answerable, stopLc == head.lc {
                            clearStop = true
                        }
                    }
                }
                // `Reducer.swift:1536-1539` sets `rowAnsweredNothing` for an ignored row action
                // while signed in and not lost, and `Reducer.swift:775` clears it whenever no
                // delivered row remains (`deliveredRow == nil`).
                if action.sentState == .ignored, tap.fromRow, hasOwnDeliveredRow {
                    markRowAnsweredNothing = true
                }
                if tap.answer.isInOrLate, action.sentState != .ignored, let existingStop = stopLc, head.lc > existingStop {
                    clearStop = true
                }
            }
            return .tap(
                action: action,
                clearStop: clearStop,
                markRowAnsweredNothing: markRowAnsweredNothing
            )
        }
    }

    /// Decides whether any unread actions owe promotion now that the countdown is held locally,
    /// marking invalid ones `.ignored` (never `.refused`, lead ruling Q2) and clearing `stopLc`
    /// when an ignored promoted action owned it.
    /// Port of `.promote` guard & step (`Reducer.swift:166, 1436-1457`).
    public static func promoteDecision(
        actions: [CountdownActionRecord],
        foldHeld: Bool,
        answerable: Bool,
        stopLc: Int64?
    ) -> CountdownPromoteDecision? {
        guard foldHeld, actions.contains(where: \.unread) else { return nil }
        var updated = actions
        var promotedLcs: [Int64] = []
        var ignoredLcs: [Int64] = []
        var clearStop = false
        var remainingStopLc = stopLc
        for index in updated.indices where updated[index].unread {
            let lc = updated[index].lc
            promotedLcs.append(lc)
            updated[index].unread = false
            if !answerable {
                updated[index].sentState = .ignored
                ignoredLcs.append(lc)
                if remainingStopLc == lc {
                    remainingStopLc = nil
                    clearStop = true
                }
            }
        }
        return CountdownPromoteDecision(
            updatedActions: updated,
            promotedLcs: promotedLcs,
            ignoredLcs: ignoredLcs,
            clearStop: clearStop
        )
    }

    /// Picks the single countdown action eligible to dispatch next for an account, or `nil` when
    /// countdown dispatch must wait:
    /// - Sampled-clock gate (G2): returns `nil` while `sampledServerNowMs == nil`.
    /// - One at a time: returns `nil` while any action for the account is `.inFlight`.
    /// - Strict `lc` order: examines the lowest-`lc` action with `sentState == .queued`.
    /// - Unread hold barrier: returns `nil` when that lowest-`lc` queued action has `unread == true`,
    ///   holding both it and every higher-`lc` action until promotion.
    /// Port of `.dispatch` guard (`Reducer.swift:322-325`).
    public static func nextDispatchableAction(
        actions: [CountdownActionRecord],
        sampledServerNowMs: UInt64?
    ) -> CountdownActionRecord? {
        guard sampledServerNowMs != nil else { return nil }
        guard !actions.contains(where: { $0.sentState == .inFlight }) else { return nil }
        let ordered = actions.sorted { $0.lc < $1.lc }
        guard let next = ordered.first(where: { $0.sentState == .queued }) else { return nil }
        guard !next.unread else { return nil }
        return next
    }

    /// Decides at outbox dispatch whether a queued countdown action must be marked `.dropped` and
    /// never sent (§14 T24, R11; ports `Reducer.swift:1315-1322`).
    /// Drops only when the sampled server clock has reached or passed `fold.endServerMs` — never
    /// merely because the fold is terminal (e.g. cancelled before `end`).
    /// Post-end plain reactions (`action.postEnd == true`) are exempt so they still send after zero.
    public static func shouldDropAtDispatch(
        action: CountdownActionRecord,
        fold: CountdownOrderFold,
        sampledServerNowMs: UInt64?
    ) -> Bool {
        guard fold.held, !action.postEnd else { return false }
        guard let now = sampledServerNowMs else { return false }
        return now >= fold.endServerMs
    }
}
