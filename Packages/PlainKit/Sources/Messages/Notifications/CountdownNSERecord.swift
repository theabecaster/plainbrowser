import Foundation
import MessagesCore
import PlainShared

// The countdown card's record from the notification extension, for a countdown that comes while
// Plain is closed. The server starts the card by push-to-start; the extension, which decrypts the
// message's own push, writes the record the card draws, under the same rules as Plain's
// (`computeRecord`): words, name and face only under Show Previews Always or When Unlocked, never
// for a hidden message or Hide Media. It only adds a record no one has written: Plain's own always
// wins. Under Never it takes the words and faces off every record of the account instead.

public enum CountdownNSERecord {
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

    /// What happened: a running Plain is told to look again when anything changed.
    public enum Outcome: Equatable, Sendable {
        case nothing
        case wrote
        case redacted
        /// Records that were over, cancelled or replaced went, or a +5 moved an end.
        case cleaned
    }

    /// Nil when nothing may be written: no account, not a new countdown, a hidden message or Hide
    /// Media (no `countdownWords`), Show Previews Never, a sender the plan does not name, or a
    /// countdown past its end.
    static func content(
        plan: NotificationPlan, accountTag: String, previews: Previews, wallNowMs: UInt64, avatars: URL?
    ) -> CountdownRecordContent? {
        guard previews.showsWords,
              case .countdown(let key, let durationS, let senderTs, let senderID, _)? = plan.countdown,
              let words = plan.countdownWords?.trimmingCharacters(in: .whitespacesAndNewlines), !words.isEmpty,
              let sender = plan.sender, sender.accountID == senderID,
              let conversation = plan.conversation, let message = plan.messageID
        else { return nil }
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
        record.overServerMs = CountdownRecordContent.overServerMs(endServerMs: endMs)
        record.senderID = senderID.uuidString.lowercased()
        record.fromExtension = true
        // Only a picture already in the App Group, named by its SHA-256; never fetched here.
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

    /// Writes this push's countdown record, or under Never takes the words off every record of the
    /// account. Show Previews and the signed-in account can change between the decision and the
    /// write, so both are checked again with the record lock held. A key that already has a record,
    /// anyone's, is left.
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
        let push = cleaningPush(plan)
        let now = await previews()
        let record = plan.flatMap { content(plan: $0, accountTag: tag, previews: now, wallNowMs: wallNowMs, avatars: avatars) }
        // Nothing to add, change or delete: no lock at all.
        if record == nil, now.showsWords, push.extend == nil,
           let peek = store.peekRecords(),
           !peek.values.contains(where: {
               $0.accountTag == tag && CountdownRecordCleaning.removes($0, push: push, marked: [], wallNowMs: wallNowMs)
           }),
           markedKeys().isDisjoint(with: peek.values.filter { $0.accountTag == tag }.map(\.key)) {
            return .nothing
        }
        // One hold: the new record first, then the account's records that are over, cancelled or
        // replaced go (the privacy policy promises it), and under Never every record loses its
        // words. The session, the plan and the extension's marks are read again inside,
        // synchronously (`SharedFileLock`). Show Previews, an async read, is read just before
        // (`now`) and just after.
        let done: (written: [String: Int], changed: Bool)? = store.updateCheckedNow(
            wait: lockWait, gate: gate, precheck: { sameSession() }
        ) { rev, records in
            let marked = markedKeys()
            var written: [String: Int] = [:]
            if let record, records[record.key] == nil, !marked.contains(record.key), stillShows() {
                rev += 1
                var stamped = record
                stamped.rev = rev
                // The clock offset Plain measured, so the card and the deletion place the server's
                // times as Plain does.
                if let offset = records.values.first(where: { $0.accountTag == tag && $0.serverMinusWallMs != 0 })?.serverMinusWallMs {
                    stamped.serverMinusWallMs = offset
                }
                records[record.key] = stamped
                written[record.key] = rev
            }
            let cleaned = CountdownRecordCleaning.apply(
                to: &records, rev: &rev, accountTag: tag, push: push,
                marked: marked.subtracting(written.keys), wallNowMs: wallNowMs
            )
            written.merge(cleaned.standIns) { $1 }
            var changed = cleaned.changed || !written.isEmpty
            if !now.showsWords { changed = redact(&records, rev: &rev, tag: tag) || changed }
            return (record.flatMap { written[$0.key] != nil } == true ? written : [:], changed)
        }
        guard let done, done.changed else { return .nothing }
        guard !done.written.isEmpty else { return now.showsWords ? .cleaned : .redacted }
        // Show Previews changed while it wrote. Never: every record of the account loses its words.
        // Otherwise the mark follows the setting on the records written here, while each is
        // unchanged (Plain may have written its own since). Past the deadline the gate is closed
        // and this writes nothing: Plain's next pass, or the next push, reads the setting again.
        let after = await previews()
        guard after != now else { return .wrote }
        let written = done.written
        _ = store.updateCheckedNow(wait: lockWait, gate: gate, precheck: { sameSession() }) { rev, records in
            if !after.showsWords {
                _ = redact(&records, rev: &rev, tag: tag)
                return
            }
            for (slot, writtenRev) in written {
                guard var r = records[slot], r.rev == writtenRev, r.accountTag == tag, r.words == .full else { continue }
                rev += 1
                r.face?.sensitive = !after.always
                r.rev = rev
                records[slot] = r
            }
        }
        return .wrote
    }

    /// What `plan` says for the account's other countdowns: a new one replaces its sender's own in
    /// the chat.
    static func cleaningPush(_ plan: NotificationPlan?) -> CountdownRecordCleaning.Push {
        guard let plan, let conversation = plan.conversation?.uuidString else { return .init() }
        switch plan.countdown {
        case .countdown(let key, let durationS, let senderTs, let sender, _)?:
            return .init(newCountdown: (key, sender.uuidString.lowercased(), senderTs, senderTs &+ durationS &* 1_000, conversation))
        case .change(let target, _, _, true)?:
            return .init(cancel: (target, conversation))
        case .change(let target, _, let seq, false)?:
            return .init(extend: (target, seq))
        case nil:
            return .init()
        }
    }

    /// Takes the words, name and photo off every record of `tag`.
    private static func redact(_ records: inout [String: CountdownRecordContent], rev: inout Int, tag: String) -> Bool {
        var any = false
        for (key, r) in records where r.accountTag == tag && r.words == .full {
            any = true
            var redacted = CountdownEffects.redacted(r)
            rev += 1
            redacted.rev = rev
            records[key] = redacted
        }
        return any
    }
}

final class CountdownNSERecordDone: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    var isDone: Bool { lock.withLock { done } }
    func finish() { lock.withLock { done = true } }
}
