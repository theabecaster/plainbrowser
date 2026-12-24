import Foundation
import MessagesCore

// Notification Service Extension countdown reminder removals (docs/research/chat-timer-plan.md
// §13.3 "The extension's removals"). Remove-only: never adds or moves a notification request and
// never touches delivered rows. All disk and lock I/O runs off the main thread. Zero output calls
// (V5).

/// Small port for removing pending local notification requests by identifier from the Notification
/// Service Extension. Production wraps `UNUserNotificationCenter.current()`; tests inject a fake
/// that records calls in order.
public protocol CountdownPendingReminderRemoving: Sendable {
    func removePending(identifiers: [String])
}

/// Extension-side pending reminder removal against Plain's App Group verification records, removal
/// marks, and shared per-key effect lock (chat-timer-plan §13.3 "The extension's removals").
/// A valid cancel (`.change` with `isCancel == true`, matching key, same sender, higher seq, before
/// the stored end) marks and removes that countdown's reminder. A newer countdown (`.countdown`)
/// marks and removes the reminder of every countdown its own sender still runs in that chat (a
/// sender replaces their own, owner 2026-12-15; plan §14 L1). `+5` extensions match nothing and
/// return early without reading any verification files.
public enum CountdownNSERemoval {
    /// Whether a countdown push may remove a pending reminder: a cancel, or a newer countdown
    /// (which replaces its sender's own); never a `+5`. The extension's caller asks this first.
    public static func mayRemoveReminders(_ countdown: CountdownPush) -> Bool {
        switch countdown {
        case .countdown: true
        case .change(_, _, _, let isCancel): isCancel
        }
    }

    /// Checks `plan` against the signed-in account's verification records. A cancel (`.change`
    /// with `isCancel == true`) matches the record of its key; a newer countdown (`.countdown`)
    /// matches every record of its sender in its chat with a lower `seq` (the replaced ones). On a
    /// match (same account tag, conversation and sender, higher `seq`, and estimated server time
    /// before `endServerMs`), writes the NSE removal mark first, removes the pending reminder
    /// outside the lock, then acquires the shared effect lock (bounded by
    /// `CountdownChoices.nseEffectLockDeadlineMs` and `deadline`) to remove it again — falling
    /// back to a second lock-free removal if the lock times out or is unavailable. A `+5`
    /// extension returns early without reading any files.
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
            // A `+5` extension (`isCancel == false`) removes nothing and reads no file.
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

    /// Marks, then removes `record`'s pending reminder outside the lock and again under it.
    private static func removeReminder(
        of record: CountdownVerificationRecord,
        accountTag tag: String,
        nseFiles: any CountdownNSEFilesLike,
        lock: CountdownEffectLock,
        remover: any CountdownPendingReminderRemoving,
        deadline: ContinuousClock.Instant
    ) async {
        let key = record.key
        // 1. Write the durable NSE removal mark first; if the mark write fails, still remove.
        await CountdownNSEFiles.offMain {
            do {
                try nseFiles.writeMark(accountTag: tag, key: key)
            } catch {
                // Best-effort mark write: proceed with pending removal even on disk error.
            }
        }

        let reminderID = CountdownEffects.reminderID(accountTag: tag, key: key)

        // 2. Remove immediately outside the lock so a stalled holder never blocks the first try.
        remover.removePending(identifiers: [reminderID])

        // 3. Remove again under the shared per-key effect lock (catching an in-flight add of
        //    Plain's), bounded by both the per-key cap and the caller's overall deadline.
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

    /// Exact comparison `wallNowMs + serverMinusWallMs < endServerMs` in signed arithmetic without
    /// integer overflow.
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
