import Foundation

/// The rules of storage §6 "Own actions, self copies and deletion" (I1 to I5, R1 to R4) as a pure
/// state machine over one conversation on one device: the reference the store's tests compare
/// against. Leaves out attachments, counters, search and how receipts are shown.
public struct ConversationLedger: Equatable, Sendable {
    public struct MessageKey: Hashable, Sendable {
        public let author: ID16
        public let clientID: ID16

        public init(author: ID16, clientID: ID16) {
            self.author = author
            self.clientID = clientID
        }
    }

    public enum MessageState: Equatable, Sendable {
        case queued, sent, failed
        /// State 4: terminal. Never gets content again, never leaves (I4).
        case unsent
    }

    public struct Reaction: Equatable, Sendable {
        /// Nil after a removal: the row stays with its `seq`, so an older reaction cannot return.
        public var emoji: String?
        public var seq: UInt64
    }

    public struct Message: Equatable, Sendable {
        public var seq: UInt64?
        public var sentAt: UInt64
        public var state: MessageState
        public var content: Body?
        /// Kind 4, "Waiting for this message.": never authenticated, never an effect's target.
        public var isPlaceholder = false
        public var editCount = 0
        public var lastEffectSeq: UInt64 = 0
        public var history: [Body] = []
        public var cardFilled = false
        public var reactions: [ID16: Reaction] = [:]
    }

    public struct FailureKey: Hashable, Sendable {
        /// The row's claimed sender account: unauthenticated, like the rest of the key.
        public let sender: ID16
        public let senderDevice: ID16
        public let clientID: ID16
    }

    public enum OutboxKind: Equatable, Sendable { case message, edit, reaction, unsend, other }
    public enum OutboxState: Equatable, Sendable { case ready, sealed, accepted, failed, expired }

    public struct OutboxItem: Equatable, Sendable {
        public var kind: OutboxKind
        public var state: OutboxState
        public var target: MessageKey?
        /// Emptied when the target was unsent while this item was sealed (S6.6).
        public var hasContent = true
    }

    /// An authenticated envelope from the queue. The replay check is `ingest`'s first act, in the
    /// same transaction as the outcome (R1).
    public struct Incoming: Equatable, Sendable {
        public let sender: ID16
        public let senderDevice: ID16
        public let clientID: ID16
        public let seq: UInt64
        public let sentAt: UInt64
        public let body: Body

        public init(sender: ID16, senderDevice: ID16, clientID: ID16, seq: UInt64, sentAt: UInt64, body: Body) {
            self.sender = sender
            self.senderDevice = senderDevice
            self.clientID = clientID
            self.seq = seq
            self.sentAt = sentAt
            self.body = body
        }

        public var replayKey: ReplayKey { ReplayKey(senderAccount: sender, senderDevice: senderDevice, clientID: clientID) }
    }

    public enum IngestOutcome: Equatable, Sendable {
        /// A replay key existed: no other effect, whoever sent it (R1).
        case duplicate
        case applied
        /// An effect whose target is not stored yet; applied when the target is inserted.
        case parked
        /// A message kind at or below `cleared_seq`: the replay key only (R4's gate).
        case gated
        /// Consumed (the key is written) but the effect failed its checks and changed nothing.
        case dropped
        /// A `resend` with nothing to fill: dropped, and writes nothing at all (S6.5).
        case ignored
    }

    public enum Answer: Equatable, Sendable {
        case accepted(seq: UInt64)
        /// Cannot happen in an honest flow; a bundle with this id is committed, so: as accepted.
        case idReused(seq: UInt64)
        /// Stale membership, stale prekey or changed devices: nothing was recorded; reseal.
        case reseal
        /// Blocked, not a member, too large.
        case refused
        /// The client id is older than 30 days.
        case expired
    }

    public let ownAccount: ID16
    public let ownDevice: ID16
    public private(set) var clearedSeq: UInt64 = 0
    /// The highest `seq` this device has processed for the conversation (`max(last_seq, ingest_seq)`).
    public private(set) var processedSeq: UInt64 = 0
    public private(set) var messages: [MessageKey: Message] = [:]
    public private(set) var replay: Set<ReplayKey> = []
    /// True while the failure row still has its placeholder.
    public private(set) var failures: [FailureKey: Bool] = [:]
    public private(set) var parked: [MessageKey: [Incoming]] = [:]
    public private(set) var outbox: [ID16: OutboxItem] = [:]

    public init(ownAccount: ID16, ownDevice: ID16) {
        self.ownAccount = ownAccount
        self.ownDevice = ownDevice
    }

    // MARK: - Receiving (I1, I2, R1, R2)

    /// One authenticated envelope, in queue order, this device's own `self` copy included (R2): no
    /// rule reads an outbox row to decide whether it applies (I5).
    public mutating func ingest(_ e: Incoming) -> IngestOutcome {
        processedSeq = max(processedSeq, e.seq)
        // R1.
        if replay.contains(e.replayKey) { return .duplicate }
        if case .resend(let original) = e.body { return ingestResend(e, original) }
        replay.insert(e.replayKey)
        // R3: the queue has the item, so nothing is left to send or to draw.
        if e.sender == ownAccount { outbox[e.clientID] = nil }
        return apply(e, at: e.seq)
    }

    private mutating func apply(_ e: Incoming, at seq: UInt64) -> IngestOutcome {
        let key = MessageKey(author: e.sender, clientID: e.clientID)
        if !(e.body.kind?.isMessage ?? true), let placeholder = messages[key], placeholder.isPlaceholder {
            // The row that did not open was an effect: it applies at the placeholder's `seq`, so a
            // newer edit applied meanwhile stays.
            messages[key] = nil
            clearFailures(for: key)
            return apply(e, at: placeholder.seq ?? seq)
        }
        switch e.body {
        case .text, .card, .media, .file, .unknown:
            // R4's gate: a message row is inserted, and a `seq` is set, only above `cleared_seq`.
            guard seq > clearedSeq else { return .gated }
            if var row = messages[key] {
                if row.isPlaceholder {
                    // A message that opens later fills its placeholder in place (S6.5).
                    row = Message(seq: seq, sentAt: e.sentAt, state: .sent, content: e.body)
                    clearFailures(for: key)
                } else {
                    // S6.18: the copy fills only delivery fields, so it cannot undo a later edit or
                    // bring back an unsent message (I4).
                    if row.seq == nil { row.seq = seq }
                    if row.state == .queued || row.state == .failed { row.state = .sent }
                }
                messages[key] = row
            } else {
                messages[key] = Message(seq: seq, sentAt: e.sentAt, state: .sent, content: e.body)
            }
            releaseParked(for: key)
            return .applied
        case .editText(let target, _), .editCard(let target, _), .editObject(let target, _), .unsend(let target, _, _):
            return applyEffect(e, on: MessageKey(author: e.sender, clientID: target), at: seq)
        case .reaction(let target, let author, _, _):
            return applyEffect(e, on: MessageKey(author: author, clientID: target), at: seq)
        case .sync(.deleteConversation(_, let through, _)):
            guard e.sender == ownAccount else { return .dropped }
            delete(through: through, own: false)
            return .applied
        case .receipt, .groupMeta, .profile, .resendRequest, .sync, .typing, .resend:
            return .applied
        }
    }

    /// Another account's placeholder with the same client id keeps its failure rows.
    private mutating func clearFailures(for key: MessageKey) {
        failures = failures.filter { !($0.key.sender == key.author && $0.key.clientID == key.clientID && $0.value) }
    }

    private mutating func applyEffect(_ e: Incoming, on target: MessageKey, at seq: UInt64) -> IngestOutcome {
        guard var row = messages[target], !row.isPlaceholder else {
            // The target is not stored yet, or only as a placeholder: park (S6.5).
            parked[target, default: []].append(Incoming(
                sender: e.sender, senderDevice: e.senderDevice, clientID: e.clientID, seq: seq, sentAt: e.sentAt, body: e.body
            ))
            return .parked
        }
        // Unsend is terminal: later edits and reactions to it are dropped (I4).
        guard row.state != .unsent else { return .dropped }
        switch e.body {
        case .editText(_, let text):
            // Card enrichment (`card_data`) is ordered apart, so a text edit applies before or
            // after it.
            let edited: Body
            switch row.content {
            case .text(_, let mentions): edited = .text(text: text, mentions: mentions)
            case .card(let card, _): edited = .card(card, text: text)
            case .media(let items, _): edited = .media(items: items, text: text)
            case .file(let file, _): edited = .file(file, text: text)
            default: return .dropped
            }
            guard e.sentAt <= row.sentAt + MessagesRules.editWindowMs, row.editCount < MessagesRules.maxEdits else { return .dropped }
            row.editCount += 1
            // An older text edit changes no text and writes no history, but still counts toward the
            // 5 (L5).
            if seq > row.lastEffectSeq {
                if let current = row.content { row.history.append(current) }
                row.content = edited
                row.lastEffectSeq = seq
            }
        case .editCard(_, let data):
            // Once per target, within 24 h, only for a card that has only its address, which must
            // stay the same. It does not count toward the 5.
            guard case .card(let card, let text) = row.content, card.isOnlyURL, !row.cardFilled, data.url == card.url,
                  e.sentAt <= row.sentAt + MessagesRules.cardDataWindowMs
            else { return .dropped }
            row.content = .card(data, text: text)
            row.cardFilled = true
        case .editObject:
            // It changes the attachment's own row, which this model does not hold, and nothing here.
            return .applied
        case .unsend:
            guard e.sentAt <= row.sentAt + MessagesRules.unsendAcceptWindowMs else { return .dropped }
            messages[target] = row
            erase(target)
            return .applied
        case .reaction(_, _, let emoji, let remove):
            // A reaction replaces the reactor's row only when its `seq` is higher.
            if let existing = row.reactions[e.sender], existing.seq >= seq { return .dropped }
            row.reactions[e.sender] = Reaction(emoji: remove ? nil : emoji, seq: seq)
        default:
            return .dropped
        }
        messages[target] = row
        return .applied
    }

    /// Applied in `seq` order, in the transaction that inserts the target.
    private mutating func releaseParked(for key: MessageKey) {
        guard let waiting = parked.removeValue(forKey: key) else { return }
        for e in waiting.sorted(by: { $0.seq < $1.seq }) { _ = applyEffect(e, on: key, at: e.seq) }
    }

    /// Unsend erases in one transaction (S6.6). Unsealed outbox items that target it go; sealed
    /// ones keep only their bundle.
    private mutating func erase(_ key: MessageKey) {
        guard var row = messages[key] else { return }
        row.content = nil
        row.state = .unsent
        row.editCount = 0
        row.lastEffectSeq = 0
        row.history = []
        row.cardFilled = false
        row.reactions = [:]
        messages[key] = row
        parked[key] = nil
        for (id, item) in outbox where item.target == key && item.kind != .unsend {
            if item.state == .sealed || item.state == .accepted {
                outbox[id]?.hasContent = false
            } else {
                outbox[id] = nil
            }
        }
    }

    /// A row that did not open: only its cleartext fields are known. Returns whether a placeholder
    /// was stored; without one, no `resend_request` goes either. No replay key is written, so a
    /// forged row cannot block the real message.
    public mutating func ingestUndecryptable(
        claimedSender: ID16, claimedDevice: ID16, clientID: ID16, seq: UInt64, nowMs: UInt64
    ) -> Bool {
        processedSeq = max(processedSeq, seq)
        let failure = FailureKey(sender: claimedSender, senderDevice: claimedDevice, clientID: clientID)
        let key = MessageKey(author: claimedSender, clientID: clientID)
        let time = Identifiers.clientIDTimestamp(clientID)
        let refuse =
            seq <= clearedSeq  // (e) R4's gate
            || failures[failure] != nil  // (d) it has its placeholder, was refused one, or it was deleted
            || messages[key] != nil  // (a) already a message row…
            || replay.contains { $0.senderAccount == claimedSender && $0.clientID == clientID }  // …or consumed, under any device
            || time.map { $0 > nowMs + MessagesRules.clockSkewAheadMs || $0 + Keeping.long.recipientMaxAgeMs < nowMs } ?? true  // (b)
            || claimedDevice == ownDevice  // (c) it holds the content itself
        if refuse {
            if failures[failure] == nil { failures[failure] = false }
            return false
        }
        failures[failure] = true
        messages[key] = Message(seq: seq, sentAt: time ?? nowMs, state: .sent, content: nil, isPlaceholder: true)
        return true
    }

    /// Applies only when its original's failure row, from the same sender device, still has its
    /// placeholder and the original has no replay key; otherwise it writes nothing (protocol §11
    /// rule 3, S6.5).
    private mutating func ingestResend(_ e: Incoming, _ original: Body.ResendOriginal) -> IngestOutcome {
        let failure = FailureKey(sender: e.sender, senderDevice: e.senderDevice, clientID: original.clientID)
        let key = MessageKey(author: e.sender, clientID: original.clientID)
        let originalKey = ReplayKey(senderAccount: e.sender, senderDevice: e.senderDevice, clientID: original.clientID)
        guard failures[failure] == true, let placeholder = messages[key], placeholder.isPlaceholder,
              !replay.contains(originalKey), let seq = placeholder.seq, let inner = try? Body.parse(original.body),
              inner.kind != .resend, inner.kind != .resendRequest, inner.kind != .typing,
              EnvelopeMatrix.allows(kind: inner.kind, envelopeClass: original.envelopeClass, notify: original.notify),
              original.envelopeClass != .selfCopy || e.sender == ownAccount
        else { return .ignored }
        replay.insert(e.replayKey)
        replay.insert(originalKey)
        let recovered = Incoming(
            sender: e.sender, senderDevice: e.senderDevice, clientID: original.clientID, seq: seq, sentAt: original.senderTs,
            body: inner
        )
        if inner.kind?.isMessage ?? true {
            return apply(recovered, at: seq)
        }
        // An effect applies at the placeholder's `seq`, checked like any effect released late (L5).
        failures[failure] = nil
        messages[key] = nil
        return apply(recovered, at: seq)
    }

    // MARK: - Own actions (S6.13)

    /// No send writes a replay key.
    public mutating func send(clientID: ID16, body: Body, sentAt: UInt64) {
        let key = MessageKey(author: ownAccount, clientID: clientID)
        guard messages[key] == nil, !replay.contains(ReplayKey(senderAccount: ownAccount, senderDevice: ownDevice, clientID: clientID))
        else { return }
        messages[key] = Message(seq: nil, sentAt: sentAt, state: .queued, content: body)
        outbox[clientID] = OutboxItem(kind: .message, state: .ready, target: nil)
    }

    /// Writes only the outbox item: the stored rows change when its own envelope is ingested, in
    /// `seq` order with everyone else's (I1).
    public mutating func sendEffect(clientID: ID16, kind: OutboxKind, target: MessageKey) {
        guard messages[target].map({ $0.state != .unsent && !$0.isPlaceholder }) ?? false else { return }
        outbox[clientID] = OutboxItem(kind: kind, state: .ready, target: target)
    }

    /// Erases the local rows at once, in the same transaction as its outbox item. An own message
    /// never POSTed is cancelled instead: nothing is sent.
    public mutating func sendUnsend(clientID: ID16, target: ID16) {
        let key = MessageKey(author: ownAccount, clientID: target)
        guard let row = messages[key], row.state != .unsent, !row.isPlaceholder else { return }
        erase(key)
        if let item = outbox[target], item.kind == .message, item.state == .ready {
            outbox[target] = nil
            return
        }
        outbox[clientID] = OutboxItem(kind: .unsend, state: .ready, target: key)
    }

    public mutating func markSealed(_ clientID: ID16) {
        if outbox[clientID]?.state == .ready { outbox[clientID]?.state = .sealed }
    }

    /// S6.15: when the outbox row is gone (its envelope was ingested first, or it was deleted), the
    /// answer changes nothing (R3).
    public mutating func answer(_ clientID: ID16, _ answer: Answer) {
        guard let item = outbox[clientID] else { return }
        let key = MessageKey(author: ownAccount, clientID: clientID)
        switch answer {
        case .accepted(let seq), .idReused(let seq):
            guard item.kind == .message else {
                // An accepted edit or reaction stays, as the pending drawing, until its own
                // envelope is ingested.
                if case .accepted = answer, item.kind == .edit || item.kind == .reaction {
                    outbox[clientID]?.state = .accepted
                } else {
                    outbox[clientID] = nil
                }
                return
            }
            outbox[clientID] = nil
            processedSeq = max(processedSeq, seq)
            guard seq > clearedSeq else {
                deleteMessage(key)
                return
            }
            if var row = messages[key] {
                if row.seq == nil { row.seq = seq }
                if row.state != .unsent { row.state = .sent }
                messages[key] = row
            }
        case .reseal:
            // An item whose content was emptied cannot be resealed: it is deleted.
            if item.hasContent { outbox[clientID]?.state = .ready } else { outbox[clientID] = nil }
        case .refused, .expired:
            guard item.kind == .message, let row = messages[key], row.state != .unsent else {
                // An unsent message only loses its outbox row; a refused effect changed nothing.
                outbox[clientID] = nil
                return
            }
            outbox[clientID]?.state = answer == .refused ? .failed : .expired
            messages[key]?.state = .failed
        }
    }

    /// The old id stops naming a message, so its key is written in the same transaction (R4): a
    /// late copy of the old send cannot add a second bubble. An unsent message has no Retry (I4).
    public mutating func retry(_ clientID: ID16, newClientID: ID16) {
        let old = MessageKey(author: ownAccount, clientID: clientID)
        let new = MessageKey(author: ownAccount, clientID: newClientID)
        guard let row = messages[old], row.state == .failed, messages[new] == nil else { return }
        writeOwnKey(clientID)
        messages[old] = nil
        outbox[clientID] = nil
        var moved = row
        moved.state = .queued
        moved.seq = nil
        messages[new] = moved
        outbox[newClientID] = OutboxItem(kind: .message, state: .ready, target: nil)
        if let effects = parked.removeValue(forKey: old) { parked[new] = effects }
    }

    // MARK: - Deletion (R4, S6.6a)

    /// R4: when a client id of this account stops naming a message row on this device.
    private mutating func writeOwnKey(_ clientID: ID16) {
        replay.insert(ReplayKey(senderAccount: ownAccount, senderDevice: ownDevice, clientID: clientID))
    }

    /// Writes the key of a row this account authored. A placeholder writes none, since it was never
    /// authenticated; its failure row stays, so the same ciphertext makes no second placeholder.
    public mutating func deleteMessage(_ key: MessageKey) {
        guard let row = messages.removeValue(forKey: key) else { return }
        if row.isPlaceholder {
            for (f, has) in failures where has && f.sender == key.author && f.clientID == key.clientID { failures[f] = false }
        } else if key.author == ownAccount {
            writeOwnKey(key.clientID)
        }
        parked[key] = nil
        if key.author == ownAccount { outbox[key.clientID] = nil }
        for (id, item) in outbox where item.target == key { outbox[id] = nil }
    }

    /// The cutoff is everything this device has processed; rows without a `seq` go too. Returns it,
    /// the `through_seq` of the `sync` item for the other devices.
    public mutating func deleteConversation() -> UInt64 {
        let cutoff = processedSeq
        delete(through: cutoff, own: true)
        return cutoff
    }

    private mutating func delete(through cutoff: UInt64, own: Bool) {
        for (key, row) in messages {
            // A `sync` from another device keeps messages with a higher `seq` or none.
            if own || row.seq.map({ $0 <= cutoff }) ?? false { deleteMessage(key) }
        }
        if own {
            outbox = [:]
            parked = [:]
        } else {
            for (key, effects) in parked {
                let kept = effects.filter { $0.seq > cutoff }
                parked[key] = kept.isEmpty ? nil : kept
            }
        }
        clearedSeq = max(clearedSeq, cutoff)
    }
}

extension ConversationLedger {
    mutating func wipeOutboxForTesting() { outbox = [:] }
}
