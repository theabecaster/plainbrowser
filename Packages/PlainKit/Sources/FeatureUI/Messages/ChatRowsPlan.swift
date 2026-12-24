#if os(iOS)
import BrowserCore
import CoreGraphics
import Foundation

/// What showing a new set of rows takes, worked out next to the rows' measure: off the main thread
/// for a long history, so a message that comes in costs the main thread what it changed, not the
/// whole history (chat-send-scroll lane, owner 2026-12-10: "ensure its smooth and performant").
/// Every pass over the rows (the change's shape, the rows changed in place, the messages that came
/// in, the index by message, the rows' tops) is done here; `apply` swaps the results in and
/// touches only the rows on screen.
nonisolated struct ChatRowsPlan: @unchecked Sendable {
    enum Shape: Equatable {
        /// The same rows: some changed in place (`changedInPlace`).
        case same
        /// Rows added at the end, the rest as they were.
        case appended(from: Int)
        /// Anything else: a window that slid, an earlier page above, a row gone, an order the
        /// server set.
        case other
    }

    var rows: [ChatRowLayout]
    /// The rows' heights and tops (`ChatCollectionLayout`), and the height of them all.
    var heights: [CGFloat]
    var tops: [CGFloat]
    var rowsHeight: CGFloat
    var indexByMessage: [UUID: Int]
    /// The version of the rows shown that this plan was worked out against: a plan for older rows
    /// is worked out again on the main thread (`ConversationViewController.apply`).
    var basis: Int
    var shape: Shape
    /// `.same`: the rows whose shape changed (height, cover, who read it).
    var changedInPlace: [Int] = []
    /// `.same`: someone read on, so a face moves from one message to another.
    var seenMoved = false
    /// `.same`: a key change accepted or a request's wait over: the rows close up in a glide.
    var settles = false
    /// "Sent" (or "Not sent") came under an own message that had no line: the chat makes its room.
    var lineArrives = false
    /// Messages that came in below the first row that stayed: how many, the newest, and the
    /// newest of the user's own among them.
    var freshCount = 0
    var freshNewest: UUID?
    var freshOwn: UUID?
    /// Key change rows and whether each still waits (the accept's haptic), by message: the
    /// screen looks up only the rows it accepted, never all of them (Codex review on 9931d0444).
    var keyChanges: [UUID: Bool] = [:]
    /// Messages whose photos or file are on their way up or down (`ConversationViewController.moves`):
    /// the only ones whose rings the screen watches.
    var moving: Set<UUID> = []
    /// The piles of photos the rows were measured open (a grid's reveal waits for its own rows).
    var expanded: Set<UUID> = []
    /// The first and last row ids, for the earlier page's signpost.
    var firstRow: ChatTimeline.RowID?
    /// The message currently showing a `.delivery` footer (`ChatTimeline.Status.delivery`), if any:
    /// a new own send clears it, so the send-tail fast path includes it when nearby.
    var lastDeliveryMessage: UUID?
    /// The message currently showing a `.waitingForAccept` line (`showsLine == true`), if any: a
    /// new held send clears its line, so the send-tail fast path includes it when nearby.
    var lastHeldLineMessage: UUID?
    /// The user's messages on their way, as the rows show them.
    var sending = Sending()
    /// An upload ended above a newer message, and its bar's row goes.
    var closesSendRow = false

    /// Which of the user's messages are going up or wait for one that does.
    struct Sending {
        /// Rows with the sending bar, or its row kept empty.
        var rows: Set<UUID> = []
        /// Rows kept empty until the person lets the history go.
        var kept: Set<UUID> = []
        /// "Waiting to send".
        var waiting: Set<UUID> = []
        /// Photos, videos and files still going up, covered ones too: what later messages wait for.
        var uploads: Set<UUID> = []
        /// Someone's photos and videos that came while this screen shows: their bar's row stays
        /// until the chat is next opened, so nothing moves when they are here.
        var received: Set<UUID> = []

        mutating func note(_ bubble: ChatTimeline.Bubble) {
            let id = bubble.message.id
            guard bubble.message.isOwn else {
                switch bubble.status {
                case .receiving, .keptRow: received.insert(id)
                default: break
                }
                return
            }
            if ChatTimeline.uploads(bubble.message) { uploads.insert(id) }
            switch bubble.status {
            case .uploading: rows.insert(id)
            case .keptRow:
                rows.insert(id)
                kept.insert(id)
            case .waitingTurn: waiting.insert(id)
            default: break
            }
        }

        mutating func forget(_ id: UUID) {
            rows.remove(id)
            kept.remove(id)
            waiting.remove(id)
            uploads.remove(id)
            received.remove(id)
        }
    }

    /// Works out the plan for showing `new` where `old` shows now.
    static func make(old: [ChatRowLayout], new: [ChatRowLayout], basis: Int) -> ChatRowsPlan {
        let capacity = new.count + FixedChoices.messagesSendTailLimit * 2
        var heights: [CGFloat] = []
        heights.reserveCapacity(capacity)
        var tops: [CGFloat] = []
        tops.reserveCapacity(capacity)
        var y: CGFloat = 0
        var index: [UUID: Int] = [:]
        index.reserveCapacity(capacity)
        var keyChanges: [UUID: Bool] = [:]
        var moving: Set<UUID> = []
        var lastDeliveryMessage: UUID?
        var lastHeldLineMessage: UUID?
        var sending = Sending()
        for (i, row) in new.enumerated() {
            if case .bubble(_, let bubble) = row.row {
                if ConversationViewController.moves(bubble.message) { moving.insert(bubble.message.id) }
                sending.note(bubble)
                switch bubble.status {
                case .delivery, .waitingTurn: lastDeliveryMessage = bubble.message.id
                case .waitingForAccept(_, showsLine: true): lastHeldLineMessage = bubble.message.id
                default: break
                }
            }
            tops.append(y)
            heights.append(row.height)
            y += row.height
            if row.id.part == .message { index[row.id.message] = i }
            if let change = row.keyChange { keyChanges[row.id.message] = change.isPending }
        }
        var plan = ChatRowsPlan(
            rows: new, heights: heights, tops: tops, rowsHeight: y, indexByMessage: index, basis: basis, shape: .other,
            keyChanges: keyChanges, moving: moving, firstRow: new.first?.id,
            lastDeliveryMessage: lastDeliveryMessage, lastHeldLineMessage: lastHeldLineMessage, sending: sending
        )
        // Whatever else came or went with it: under a finger no row closes (review N1). Only a row
        // that would have been kept (`keptRow`): a cover or a new status always shows at once, and
        // measuring again would only give it again (review A1).
        plan.closesSendRow = old.contains { a in
            guard a.footerIsSendRow, a.cover == nil, let i = index[a.id.message] else { return false }
            return new[i].cover == nil && new[i].hasNoStatus && new[i].height < a.height
        }
        let sameIDs = old.count == new.count && zip(old, new).allSatisfy { $0.id == $1.id }
        if sameIDs {
            plan.shape = .same
            for i in new.indices {
                let a = old[i], b = new[i]
                let hasSeen = !a.seenFaces.isEmpty || a.seenMoreText != nil || !b.seenFaces.isEmpty || b.seenMoreText != nil
                let seen = hasSeen && ConversationViewController.seenIDs(a) != ConversationViewController.seenIDs(b)
                // A bar gives way to words as tall as it, and "Waiting to send" to "Sent": a cell
                // kept off screen must hear of it too, or it comes back with its bar and its ×
                // (review A3).
                let footerMoved = (a.footerBar == nil) != (b.footerBar == nil) || a.footerText != b.footerText
                if a.height != b.height || a.cover != b.cover || seen || footerMoved { plan.changedInPlace.append(i) }
                if seen { plan.seenMoved = true }
                if a.footer == nil, b.footer != nil, case .bubble(_, let bubble) = b.row, bubble.message.isOwn { plan.lineArrives = true }
                if (a.keyChange?.isPending == true && b.keyChange?.isPending == false) || (a.footerWaits && !b.footerWaits) {
                    plan.settles = true
                }
            }
            // Its row closes with the thread's own motion, what is looked at staying still.
            if plan.closesSendRow { plan.settles = true }
            return plan
        }
        if new.count > old.count, zip(old, new).allSatisfy({ $0.id == $1.id }) {
            plan.shape = .appended(from: old.count)
            // Fast path for append (e.g. new send): `old` matches `new[0..<old.count]`, so only the
            // appended tail can contain fresh messages. Avoid allocating a full `Set(old)` when the
            // tail is small.
            if !old.isEmpty {
                let tailCount = new.count - old.count
                if tailCount <= 8 {
                    for i in old.count..<new.count where new[i].id.part == .message {
                        let id = new[i].id
                        if !old.contains(where: { $0.id == id }) {
                            plan.freshCount += 1
                            plan.freshNewest = id.message
                            if case .bubble(_, let bubble) = new[i].row, bubble.message.isOwn { plan.freshOwn = id.message }
                        }
                    }
                    return plan
                }
            }
        } else if !old.isEmpty, !new.isEmpty {
            // Fast path for a sliding window (e.g. 1 message arriving at the 3,000-row cap drops
            // 1–2 rows from the top, optionally gains a leading day/time separator at `new[0]`,
            // and appends 1–2 rows at the bottom): verify the shifted overlap without allocating
            // and hashing a 3,000-element `Set`.
            let oldWindow = old.prefix(8)
            for newStart in 0..<min(2, new.count) {
                let anchorID = new[newStart].id
                guard let oldStart = oldWindow.firstIndex(where: { $0.id == anchorID }) else { continue }
                let overlap = old.count - oldStart
                let tailStart = newStart + overlap
                let tailCount = new.count - tailStart
                if overlap > 0, tailStart <= new.count, tailCount <= 8,
                   zip(old[oldStart...], new[newStart..<tailStart]).allSatisfy({ $0.id == $1.id }) {
                    for i in tailStart..<new.count where new[i].id.part == .message {
                        let id = new[i].id
                        if !old.contains(where: { $0.id == id }) {
                            plan.freshCount += 1
                            plan.freshNewest = id.message
                            if case .bubble(_, let bubble) = new[i].row, bubble.message.isOwn { plan.freshOwn = id.message }
                        }
                    }
                    return plan
                }
            }
        }
        // Messages that came in below the first row that stayed (an earlier page comes in above
        // it, and is not counted).
        var kept = Set<ChatTimeline.RowID>(minimumCapacity: old.count)
        for row in old { kept.insert(row.id) }
        // Where the fresh rows begin: after the first row that stayed, by id. The window always
        // holds the oldest message a screen shows (`MessagesThread` leases), so some row stays
        // through any change but one: the screen's anchor gave way (thousands came in at the
        // cap) or all it showed was deleted; then all of the new window is fresh. No guess by
        // date (lead, 2026-12-11, class C; Codex review on 7e097947e: a reconnect's whole new
        // window counted nothing).
        let freshFrom: Int? = if let firstKept = new.firstIndex(where: { kept.contains($0.id) }) {
            firstKept + 1
        } else {
            old.isEmpty ? nil : 0
        }
        if let freshFrom {
            for i in freshFrom..<new.count where new[i].id.part == .message && !kept.contains(new[i].id) {
                plan.freshCount += 1
                plan.freshNewest = new[i].id.message
                if case .bubble(_, let bubble) = new[i].row, bubble.message.isOwn { plan.freshOwn = new[i].id.message }
            }
        }
        return plan
    }
}
#endif
