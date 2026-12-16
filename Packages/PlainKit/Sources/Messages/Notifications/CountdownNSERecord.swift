import Foundation
import MessagesCore
import PlainShared

// The countdown card's record from the notification extension (countdown-card-closed, owner
// 2026-12-15: a countdown that comes while Plain is closed shows its person, message and photo).
// The server starts the card by push-to-start; the extension, which decrypts the message's own
// push, writes the record the card draws, under the same rules as Plain's (`computeRecord`):
// words, name and face only under Show Previews Always or When Unlocked, never for a hidden
// message, Hide Media, or Never. It only adds a record no one has written: Plain's own record
// always wins and replaces it at Plain's next pass. Under Never it takes the words and faces off
// every record of the account instead. Measured facts: docs/research/notes.md, "A countdown card
// while Plain is closed".

public enum CountdownNSERecord {
    /// Show Previews as iOS has it for Plain.
    public struct Previews: Equatable, Sendable {
        public var always: Bool
        public var whenUnlocked: Bool

        public init(always: Bool, whenUnlocked: Bool) {
            self.always = always
            self.whenUnlocked = whenUnlocked
        }

        public static let never = Previews(always: false, whenUnlocked: false)
        public var showsWords: Bool { always || whenUnlocked }

    }

    /// What happened, for the caller (a running Plain is told to look again when anything changed).
    public enum Outcome: Equatable, Sendable {
        case nothing
        case wrote
        case redacted
    }

    /// The record for a countdown this push carries, or nil when nothing may be written: no
    /// account, not a new countdown, a hidden message or Hide Media (no `countdownWords`), Show
    /// Previews Never, a sender the plan does not name, or a countdown already past its end.
    static func content(
        plan: NotificationPlan, accountTag: String, previews: Previews, wallNowMs: UInt64, avatars: URL?
    ) -> CountdownRecordContent? {
        guard previews.showsWords,
              case .countdown(let key, let durationS, let senderTs, let senderID, _)? = plan.countdown,
              let words = plan.countdownWords?.trimmingCharacters(in: .whitespacesAndNewlines), !words.isEmpty,
              let sender = plan.sender, sender.accountID == senderID,
              let conversation = plan.conversation, let message = plan.messageID
        else { return nil }
        // Past its end (a late push): nothing to draw.
        let endMs = senderTs &+ durationS &* 1_000
        guard wallNowMs < endMs &+ CountdownChoices.nseRecordEndMarginMs else { return nil }
        var record = CountdownRecordContent(
            rev: 0, accountTag: accountTag, key: key,
            conversationID: conversation.uuidString, messageID: message.uuidString,
            words: .full, label: words, senderName: sender.name,
            startServerMs: senderTs, selection: nil, buttons: true,
            serverMinusWallMs: 0, goingNames: [], isMine: false,
            shortLabel: CountdownCardLabel.needsShortening(words) ? CountdownCardLabel.truncate(words) : nil
        )
        // Only a picture already in the App Group (the trust snapshot's copy, named by its
        // SHA-256): never fetched here; without one, the initial.
        var photo: CountdownPhotoRef?
        if let name = sender.avatar, CountdownCardPhotos.isSafeName(name), let file = avatars?.appending(path: name),
           FileManager.default.fileExists(atPath: file.path) {
            photo = CountdownPhotoRef(id: name, source: file.path)
        }
        let group = plan.group?.name.flatMap { $0.isEmpty ? nil : $0 }
        record.face = CountdownRecordFace(
            photo: photo, initial: CountdownCardFace.initial(of: sender.name),
            wash: CountdownCardFace.wash(forAccount: sender.accountID.uuidString),
            group: group, sensitive: !previews.always
        )
        return record
    }

    /// Writes this push's countdown record, or under Never takes the words off every record of
    /// the account. Every check that can change between the decision and the write (Show
    /// Previews, the signed-in account) is made again with the record lock held, right before the
    /// write. Only adds: a key that already has a record (Plain's, or another account's) is left.
    public static func apply(
        plan: NotificationPlan?,
        accountTag: String?,
        store: any CountdownRecordStoreLike,
        gate: CountdownWriteGate,
        previews: @escaping @Sendable () async -> Previews,
        sameSession: @escaping @Sendable () -> Bool,
        stillShows: @escaping @Sendable () -> Bool,
        markedKeys: @escaping @Sendable () -> Set<String>,
        avatars: URL?,
        wallNowMs: UInt64,
        lockWait: Duration
    ) async -> Outcome {
        guard let tag = accountTag, !tag.isEmpty, !CountdownAccountEffectsStore.isWildcardSignOutTag(tag), sameSession() else {
            return .nothing
        }
        let isCountdown: Bool = if case .countdown? = plan?.countdown { true } else { false }
        let now = await previews()
        // Never: every record of this account loses its words, at every push (account-wide).
        if !now.showsWords {
            return redactAll(tag: tag, store: store, gate: gate, sameSession: sameSession, lockWait: lockWait) ? .redacted : .nothing
        }
        guard isCountdown, let plan,
              let record = content(plan: plan, accountTag: tag, previews: now, wallNowMs: wallNowMs, avatars: avatars)
        else { return .nothing }
        let key = record.key
        // What can change between the decision and the write, read again with the lock held
        // (synchronous reads only, SharedFileLock): the session, the plan (hidden, Hide Media,
        // blocked, the chat) and the extension's own cancel and replace marks. Show Previews,
        // an async read, is read just before (`now`) and just after.
        let written: CountdownRecordContent?? = store.updateCheckedNow(
            wait: lockWait, gate: gate,
            precheck: { sameSession() && stillShows() && !markedKeys().contains(key) }
        ) { rev, records in
            guard records[key] == nil else { return nil }
            rev += 1
            var stamped = record
            stamped.rev = rev
            records[key] = stamped
            return stamped
        }
        guard case let stamped?? = written else { return .nothing }
        // Switched while it wrote. Never: every record of the account loses its words. Otherwise
        // the mark follows the setting, on the record written here only while it is unchanged
        // (Plain may have written its own since). Past the deadline the gate is closed and this
        // writes nothing: Plain's next pass, or the next push, reads the setting again.
        let after = await previews()
        guard after != now else { return .wrote }
        if !after.showsWords {
            _ = redactAll(tag: tag, store: store, gate: gate, sameSession: sameSession, lockWait: lockWait)
            return .wrote
        }
        _ = store.updateCheckedNow(wait: lockWait, gate: gate, precheck: { sameSession() }) { rev, records in
            guard var r = records[key], r == stamped else { return }
            rev += 1
            r.face?.sensitive = !after.always
            r.rev = rev
            records[key] = r
        }
        return .wrote
    }

    /// Takes the words, name and photo off every record of `tag` (Show Previews is Never).
    private static func redactAll(
        tag: String, store: any CountdownRecordStoreLike, gate: CountdownWriteGate,
        sameSession: @escaping @Sendable () -> Bool, lockWait: Duration
    ) -> Bool {
        store.updateCheckedNow(wait: lockWait, gate: gate, precheck: { sameSession() }) { rev, records in
            var any = false
            for (key, r) in records where r.accountTag == tag && r.words == .full {
                any = true
                var redacted = CountdownEffects.redacted(r)
                rev += 1
                redacted.rev = rev
                records[key] = redacted
            }
            return any
        } == true
    }
}

/// Whether the extension's record task has finished (read by the bounded wait).
final class CountdownNSERecordDone: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    var isDone: Bool { lock.withLock { done } }
    func finish() { lock.withLock { done = true } }
}
