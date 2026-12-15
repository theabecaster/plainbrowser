import Foundation
import MessagesCore
#if os(iOS)
import UserNotifications
#endif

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

#if os(iOS)
/// Production pending-reminder remover backed by `UNUserNotificationCenter.current()`.
public struct SystemCountdownPendingReminderRemover: CountdownPendingReminderRemoving, Sendable {
    public init() {}

    public func removePending(identifiers: [String]) {
        guard !identifiers.isEmpty else { return }
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: identifiers)
    }
}
#endif

/// Extension-side pending reminder removal against Plain's App Group verification records, removal
/// marks, and shared per-key effect lock (chat-timer-plan §13.3 "The extension's removals").
/// Only a valid cancel (`.change` with `isCancel == true`, matching key, same sender, higher seq,
/// before the stored end) marks and removes; `.countdown` pushes and `+5` extensions match nothing
/// and return early without reading any verification files.
public enum CountdownNSERemoval {
    /// Checks `plan` against the signed-in account's verification record when `plan.countdown` is a
    /// cancel (`.change` with `isCancel == true`). On a match (same account tag, conversation, key,
    /// and sender, higher `seq`, and estimated server time before `endServerMs`), writes the NSE
    /// removal mark first, removes the pending reminder outside the lock, then acquires the shared
    /// effect lock (bounded by `CountdownChoices.nseEffectLockDeadlineMs` and `deadline`) to remove
    /// it again — falling back to a second lock-free removal if the lock times out or is
    /// unavailable. Returns early without reading any files for `.countdown` pushes and `+5`
    /// extensions.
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

        // Only a cancel change (`isCancel == true`) can match; a `.countdown` push (a chat runs
        // at most one countdown at a time, so a newer countdown never removes a pending reminder)
        // and a `+5` extension (`isCancel == false`) return early without reading any files.
        guard case .change(let targetKey, let sender, let seq, let isCancel) = countdown, isCancel else {
            return
        }

        guard let record = await CountdownNSEFiles.offMain({
            nseFiles.verification(accountTag: tag, key: targetKey)
        }) else { return }

        guard matchesCancel(
            record: record,
            accountTag: tag,
            conversationID: conversationID,
            targetKey: targetKey,
            senderID: sender.uuidString,
            seq: seq,
            wallNowMs: wallNowMs
        ) else { return }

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

    private static func matchesCancel(
        record: CountdownVerificationRecord,
        accountTag: String,
        conversationID: String,
        targetKey: String,
        senderID: String,
        seq: UInt64,
        wallNowMs: UInt64
    ) -> Bool {
        guard record.accountTag == accountTag,
              record.conversationID == conversationID,
              record.key == targetKey,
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
