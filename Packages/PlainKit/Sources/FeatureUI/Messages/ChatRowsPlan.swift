#if os(iOS)
import BrowserCore
import CoreGraphics
import Foundation

/// What showing a new set of rows takes, worked out next to the rows' measure (off the main thread
/// for a long history). Every pass over the rows is here; `apply` touches only the rows on screen.
nonisolated struct ChatRowsPlan: @unchecked Sendable {
    enum Shape: Equatable {
        /// Some may have changed in place (`changedInPlace`).
        case same
        case appended(from: Int)
        case other
    }

    var rows: [ChatRowLayout]
    /// For `ChatCollectionLayout`.
    var heights: [CGFloat]
    var tops: [CGFloat]
    var rowsHeight: CGFloat
    var indexByMessage: [UUID: Int]
    /// The version of the rows shown it was worked out against: a plan for older rows is worked out
    /// again.
    var basis: Int
    var shape: Shape
    /// `.same`: the rows whose shape changed (height, cover, who read it).
    var changedInPlace: [Int] = []
    /// `.same`: someone read on, so a face moves from one message to another.
    var seenMoved = false
    /// `.same`: a key change accepted or a request's wait over: the rows close up in a glide.
    var settles = false
    /// `.same`: the rows whose reactions read differently: the pill and the rows beside it move together.
    var reacted: [Int] = []
    /// "Sent" (or "Not sent") came under an own message that had no line.
    var lineArrives = false
    /// Messages that came in below the first row that stayed.
    var freshCount = 0
    var freshNewest: UUID?
    var freshOwn: UUID?
    /// Whether each key change row still waits, by message.
    var keyChanges: [UUID: Bool] = [:]
    /// Messages whose photos or file are on their way: the only ones whose rings the screen watches.
    var moving: Set<UUID> = []
    /// The piles the rows were measured open.
    var expanded: Set<UUID> = []
    var firstRow: ChatTimeline.RowID?
    /// The message showing a `.delivery` footer: a new own send clears it, so the send-tail fast path
    /// includes it when nearby.
    var lastDeliveryMessage: UUID?
    /// The same for a `.waitingForAccept` line, which a new held send clears.
    var lastHeldLineMessage: UUID?
    var sending = Sending()
    /// An upload ended above a newer message, and its bar's row goes.
    var closesSendRow = false

    struct Sending {
        /// Rows with the sending bar, or its row kept empty.
        var rows: Set<UUID> = []
        /// Rows kept empty until the person lets the history go.
        var kept: Set<UUID> = []
        /// "Waiting to send".
        var waiting: Set<UUID> = []
        /// Photos, videos and files still going up, covered ones too: what later messages wait for.
        var uploads: Set<UUID> = []
        /// Someone's photos and videos that came while this screen shows: their bar's row stays until the
        /// chat is next opened, so nothing moves.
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
            case .uploading, .receiving: rows.insert(id)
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

    private static func media(_ row: ChatRowLayout) -> [ChatMedia] {
        if case .bubble(_, let bubble) = row.row { bubble.message.media } else { [] }
    }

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
        // Only a row that would have been kept (`keptRow`): a cover or a new status always shows at once.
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
                // A bar gives way to words as tall as it, and "Sent" takes its mark: a cell kept off screen must hear of it too, or it comes
                // back with its bar.
                let footerMoved = (a.footerBar == nil) != (b.footerBar == nil) || a.footerText != b.footerText || a.footerReceived != b.footerReceived
                // A photo that came, or waits for a tap, changes no size.
                let mediaMoved = b.media != nil && Self.media(a) != Self.media(b)
                if a.height != b.height || a.cover != b.cover || seen || footerMoved || mediaMoved || a.reactionText != b.reactionText { plan.changedInPlace.append(i) }
                if seen { plan.seenMoved = true }
                if a.reactionText != b.reactionText, a.cover == nil, b.cover == nil { plan.reacted.append(i) }
                if a.footer == nil, b.footer != nil, case .bubble(_, let bubble) = b.row, bubble.message.isOwn { plan.lineArrives = true }
                if (a.keyChange?.isPending == true && b.keyChange?.isPending == false) || (a.footerWaits && !b.footerWaits) {
                    plan.settles = true
                }
            }
            if plan.closesSendRow { plan.settles = true }
            return plan
        }
        if new.count > old.count, zip(old, new).allSatisfy({ $0.id == $1.id }) {
            plan.shape = .appended(from: old.count)
            // An append: `old` matches the start of `new`, so only the tail can hold fresh messages.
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
            // A window that slid (a message arriving at the cap drops a row or two from the top): the overlap
            // is checked without hashing every row.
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
        // An earlier page comes in above the first row that stayed, and is not counted.
        var kept = Set<ChatTimeline.RowID>(minimumCapacity: old.count)
        for row in old { kept.insert(row.id) }
        // By id, never a guess by date. No row stays only when the window's anchor gave way or all it
        // showed was deleted: then the whole window is fresh.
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
