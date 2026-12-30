import Foundation
import MessagesCore

// Pure local-order rules and journal steps for countdowns: no I/O, no clocks. A line-for-line port
// of the executable model in Tests/CountdownModelTests/Model (Derived.swift, Reducer.swift).

/// What to do with the journal's head entry.
public enum CountdownDrainDecision: Equatable, Hashable, Sendable {
    case empty
    /// The head is a `.tap`, and no queue read started after it has finished yet.
    case blockedWaitingForRead
    case cut(entry: CountdownJournalCut, newCutLc: Int64)
    /// Appends `action` to the action log, and may clear the local stop or set
    /// `rowAnsweredNothing`.
    case tap(action: CountdownActionRecord, clearStop: Bool, markRowAnsweredNothing: Bool)

    /// The head is consumed, so an existing App Group record is rewritten.
    public var rewritesRecordIfPresent: Bool {
        switch self {
        case .cut, .tap: true
        case .empty, .blockedWaitingForRead: false
        }
    }
}

/// For a countdown that was unread and is now held here.
public struct CountdownPromoteDecision: Equatable, Hashable, Sendable {
    /// Every action with `.unread` cleared; invalid ones are `.ignored`, never `.refused`.
    public var updatedActions: [CountdownActionRecord]
    /// In list order.
    public var promotedLcs: [Int64]
    /// Promoted actions marked `.ignored` because the countdown is not answerable.
    public var ignoredLcs: [Int64]
    /// An ignored action owned the local stop, so the stop must be cleared.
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

/// The fold holds more leaves of this account than were cut.
public struct CountdownLeaveCutDecision: Equatable, Hashable, Sendable {
    /// The `lc` of the `.cut` entry.
    public var cutLc: Int64
    public var newLeavesCut: Int
    public var newNextLc: Int64

    public init(cutLc: Int64, newLeavesCut: Int, newNextLc: Int64) {
        self.cutLc = cutLc
        self.newLeavesCut = newLeavesCut
        self.newNextLc = newNextLc
    }
}

public enum CountdownOrder {
    /// Held, running, and either unsampled or before `fold.endServerMs`.
    public static func notEnded(fold: CountdownOrderFold, serverNowMs: UInt64?) -> Bool {
        guard fold.held, fold.state == .running else { return false }
        guard let now = serverNowMs else { return true }
        return now < fold.endServerMs
    }

    /// `.landed` only when the action's own self-copy is stored and counted in the fold: an HTTP
    /// 200 (`.sent(seq)`) alone leaves it `.pending`.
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

    /// The highest-`lc` action that can decide the answer. Skips `.ignored` ones, pending `postEnd`
    /// plain reactions, and `.droppedLate` ones without a sampled moment strictly before the end.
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

    /// The answer and where it came from, by one rule whether running or ended.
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

    /// No suppression cut, or an In or Late answered on this device strictly after it.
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

    /// The answer every surface shows: the newest `.tap` still in the journal for `key` (`lost`
    /// ones too); else `.none` on a suppressed running countdown without a lift; else `effective`.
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

    public static func stopActive(stopLc: Int64?) -> Bool {
        stopLc != nil
    }

    public static func stopActive(local: CountdownLocalState) -> Bool {
        local.stopLc != nil
    }

    /// Whether a leave stored in the fold still owes a cut, and the values after it.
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

    /// Whether the journal's head can drain now, and its exact transition.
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
            // "After the end" is decided here, after the read, from the tap's own moment: the fold
            // at the tap may have missed a +5.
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
                // Only while a delivered row remains.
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

    /// Promotes unread actions now that the countdown is held. Invalid ones become `.ignored`,
    /// never `.refused`, and one that owned the local stop clears it.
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

    /// The one action to dispatch next for an account, or `nil` when dispatch must wait: the clock
    /// is unsampled, or an action is `.inFlight`. Strict `lc` order: an unread action at the head
    /// holds back every later one until its promotion.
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

    /// Whether a queued action is `.dropped` and never sent: only once the sampled server clock
    /// reached the end, never merely because the countdown is over (a cancel before its end). Plain
    /// reactions made after the end still go.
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
