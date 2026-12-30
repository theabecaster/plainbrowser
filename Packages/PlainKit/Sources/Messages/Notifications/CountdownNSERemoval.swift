import Foundation
import MessagesCore

// Remove-only: never adds or moves a notification request, and never touches delivered rows. All
// disk and lock I/O runs off the main thread.

/// Removes pending local notification requests; tests inject a fake.
public protocol CountdownPendingReminderRemoving: Sendable {
    func removePending(identifiers: [String])
}

/// Removes pending countdown reminders from the extension. A valid cancel (same sender, higher
/// `seq`, before the stored end) removes that countdown's reminder. A newer countdown removes those
/// its own sender still runs in that chat. A `+5` removes nothing.
public enum CountdownNSERemoval {
    /// Whether a countdown push may remove a pending reminder: a cancel or a newer countdown, never
    /// a `+5`.
    public static func mayRemoveReminders(_ countdown: CountdownPush) -> Bool {
        switch countdown {
        case .countdown: true
        case .change(_, _, _, let isCancel): isCancel
        }
    }

    /// Checks `plan` against the signed-in account's verification records: same account tag,
    /// conversation and sender, a higher `seq`, and estimated server time before `endServerMs`. On
    /// a match it writes the removal mark first, removes the reminder outside the lock, then again
    /// under the shared effect lock (bounded by `CountdownChoices.nseEffectLockDeadlineMs` and
    /// `deadline`), or without it when the lock is not had.
    ///
    /// The time check is this phone's clock at the push, never the countdown's own `at`: the push
    /// comes after its message was accepted, so "before the end now" implies "accepted before the
    /// end", the fold's condition for a replace, and a reminder the fold keeps is never removed.
    public static func remove(
        for plan: NotificationPlan,
        accountTag: String?,
        nseFiles: any CountdownNSEFilesLike,
        lock: CountdownEffectLock,
        remover: any CountdownPendingReminderRemoving,
        wallNowMs: UInt64,
        deadline: ContinuousClock.Instant
    ) async {
        guard let countdown = plan.countdown,
              let conversationID = plan.conversation?.uuidString,
              let tag = accountTag,
              !tag.isEmpty,
              !CountdownAccountEffectsStore.isWildcardSignOutTag(tag)
        else { return }

        switch countdown {
        case .change(let targetKey, let sender, let seq, let isCancel):
            guard isCancel else { return }
            guard let record = await CountdownNSEFiles.offMain({
                nseFiles.verification(accountTag: tag, key: targetKey)
            }) else { return }
            guard record.key == targetKey, matches(
                record: record, accountTag: tag, conversationID: conversationID,
                senderID: sender.uuidString, seq: seq, wallNowMs: wallNowMs
            ) else { return }
            await removeReminder(of: record, accountTag: tag, nseFiles: nseFiles, lock: lock, remover: remover, deadline: deadline)
        case .countdown(let newKey, _, _, let sender, let seq):
            let records = await CountdownNSEFiles.offMain {
                nseFiles.readVerifications(accountTag: tag)
            }
            for record in records where record.key != newKey && matches(
                record: record, accountTag: tag, conversationID: conversationID,
                senderID: sender.uuidString, seq: seq, wallNowMs: wallNowMs
            ) {
                await removeReminder(of: record, accountTag: tag, nseFiles: nseFiles, lock: lock, remover: remover, deadline: deadline)
            }
        }
    }

    private static func removeReminder(
        of record: CountdownVerificationRecord,
        accountTag tag: String,
        nseFiles: any CountdownNSEFilesLike,
        lock: CountdownEffectLock,
        remover: any CountdownPendingReminderRemoving,
        deadline: ContinuousClock.Instant
    ) async {
        let key = record.key
        // The mark comes first; if it cannot be written, the reminder is still removed.
        await CountdownNSEFiles.offMain {
            do {
                try nseFiles.writeMark(accountTag: tag, key: key)
            } catch {
            }
        }

        let reminderID = CountdownEffects.reminderID(accountTag: tag, key: key)

        // Outside the lock, so a stalled holder never blocks the first try.
        remover.removePending(identifiers: [reminderID])

        // Again under the shared per-key lock, which catches an add of Plain's in flight.
        let lockKey = CountdownEffectLock.lockKey(accountTag: tag, key: key)
        let lockDeadlineMs = min(
            CountdownChoices.nseEffectLockDeadlineMs,
            remainingMilliseconds(until: deadline)
        )
        do {
            try await lock.withLock(key: lockKey, deadlineMs: lockDeadlineMs) {
                remover.removePending(identifiers: [reminderID])
            }
        } catch CountdownEffectLock.Failure.timedOut, CountdownEffectLock.Failure.lockUnavailable {
            remover.removePending(identifiers: [reminderID])
        } catch {
            remover.removePending(identifiers: [reminderID])
        }
    }

    private static func matches(
        record: CountdownVerificationRecord,
        accountTag: String,
        conversationID: String,
        senderID: String,
        seq: UInt64,
        wallNowMs: UInt64
    ) -> Bool {
        guard record.accountTag == accountTag,
              record.conversationID == conversationID,
              record.senderID == senderID,
              seq > record.seq
        else { return false }

        return isBeforeEnd(
            wallNowMs: wallNowMs,
            serverMinusWallMs: record.serverMinusWallMs,
            endServerMs: record.endServerMs
        )
    }

    /// `wallNowMs + serverMinusWallMs < endServerMs` without integer overflow.
    private static func isBeforeEnd(wallNowMs: UInt64, serverMinusWallMs: Int64, endServerMs: UInt64) -> Bool {
        if serverMinusWallMs >= 0 {
            let (estimatedServerNow, overflow) = wallNowMs.addingReportingOverflow(UInt64(serverMinusWallMs))
            return !overflow && estimatedServerNow < endServerMs
        } else {
            let magnitude = serverMinusWallMs.magnitude
            if wallNowMs < magnitude {
                return true
            }
            return (wallNowMs - magnitude) < endServerMs
        }
    }

    private static func remainingMilliseconds(until deadline: ContinuousClock.Instant) -> UInt64 {
        let remaining = ContinuousClock.now.duration(to: deadline)
        guard remaining > .zero else { return 0 }
        let (seconds, attoseconds) = remaining.components
        guard seconds >= 0, attoseconds >= 0 else { return 0 }
        let secMs = UInt64(clamping: seconds).multipliedReportingOverflow(by: 1_000)
        if secMs.overflow { return UInt64.max }
        let attoMs = UInt64(clamping: attoseconds) / 1_000_000_000_000_000
        let total = secMs.partialValue.addingReportingOverflow(attoMs)
        return total.overflow ? UInt64.max : total.partialValue
    }
}
