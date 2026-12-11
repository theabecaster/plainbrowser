import BrowserCore
import Foundation

/// A conversation's history as the screen lists it: the messages, with the lines between them
/// (a day, a time after a long silence) and what each bubble shows because of its neighbors
/// (the sender's name on the first of a run, the avatar and the tail of space on the last, the
/// delivery state under the user's last message). Pure: no geometry, no UIKit.
nonisolated struct ChatTimeline: Sendable {
    nonisolated struct RowID: Hashable, Sendable {
        enum Part: UInt8, Sendable { case separator, message }
        var message: UUID
        var part: Part
    }

    nonisolated struct Bubble: Hashable, Sendable {
        var message: ChatMessage
        /// The first of a run by one person: the name shows above it in a group.
        var startsRun: Bool
        /// The last of a run: the avatar sits beside it and a turn's space follows.
        var endsRun: Bool
        var showsName: Bool
        var showsAvatar: Bool
        /// The line under the bubble: "Delivered", "Read", "Not sent", "Waiting to send".
        var status: Status?
    }

    nonisolated enum Status: Hashable, Sendable {
        case delivery(ChatDelivery)
        /// Not sent: the line carries Retry.
        case failed
        /// Retry was tapped: "Sending…" at once, until the send settles.
        case retrying
        /// Retry was tapped and the send failed again: "Couldn't send · Try Again".
        case failedAgain
        /// Sent, but not to these people yet: on every such message, not only the last.
        case notDelivered([String])
        /// Held until the other person accepts the user's request: the clock on every such
        /// message, and under the last of them the line, "Sends when Ana accepts" (`name` is who).
        case waitingForAccept(name: String?, showsLine: Bool)
    }

    nonisolated enum Row: Hashable, Sendable {
        /// "Today 9:41 AM", above the first message of a day or after a long silence.
        case separator(RowID, String)
        /// A line of the conversation itself.
        case notice(RowID, String)
        case bubble(RowID, Bubble)
        /// Someone's key changed: Accept while it waits, one settled line after.
        case keyChange(RowID, ChatMessage)

        var id: RowID {
            switch self {
            case .separator(let id, _), .notice(let id, _), .bubble(let id, _), .keyChange(let id, _): id
            }
        }

        var isBubble: Bool { if case .bubble = self { true } else { false } }

        /// A bubble's message: what its open stack or shown edits are kept by.
        var messageID: UUID? { if case .bubble(_, let bubble) = self { bubble.message.id } else { nil } }
    }

    var rows: [Row] = []

    /// - Parameter now: for "Today" and "Yesterday".
    /// - Parameter retrying: messages whose Retry was just tapped; `failedAgain`: those whose
    ///   Retry failed again.
    /// - Parameter acceptName: who a held message waits for (a DM's other person).
    init(
        messages: [ChatMessage], isGroup: Bool, now: Date, calendar: Calendar = .current,
        retrying: Set<UUID> = [], failedAgain: Set<UUID> = [], acceptName: String? = nil
    ) {
        rows.reserveCapacity(messages.count + messages.count / 8)
        // The user's last message that left (or tried to): its state shows under it. A failed one
        // always shows its line.
        let lastOwn = messages.lastIndex { $0.isOwn && $0.kind == .message }
        // The last message held for an accept says so in words; the ones before it show the clock.
        let lastHeld = messages.lastIndex { $0.isOwn && $0.kind == .message && $0.delivery == .waitingForAccept && $0.notDeliveredTo.isEmpty }
        var previous: ChatMessage?
        for (index, message) in messages.enumerated() {
            let newDay = previous.map { !calendar.isDate($0.date, inSameDayAs: message.date) } ?? true
            let longSilence = previous.map { message.date.timeIntervalSince($0.date) >= FixedChoices.messagesTimeBreakSeconds } ?? false
            let separated = newDay || longSilence
            if separated {
                rows.append(.separator(
                    RowID(message: message.id, part: .separator), MessagesDates.separator(message.date, now: now, calendar: calendar)
                ))
            }
            let id = RowID(message: message.id, part: .message)
            switch message.kind {
            case .notice:
                rows.append(.notice(id, message.text))
            case .keyChange:
                rows.append(.keyChange(id, message))
            case .waiting, .message:
                let next = index + 1 < messages.count ? messages[index + 1] : nil
                let startsRun = separated || !Self.continues(previous, message)
                let nextSeparated = next.map { next in
                    !calendar.isDate(next.date, inSameDayAs: message.date)
                        || next.date.timeIntervalSince(message.date) >= FixedChoices.messagesTimeBreakSeconds
                } ?? true
                let endsRun = nextSeparated || !Self.continues(message, next)
                var status: Status?
                if message.isOwn, let delivery = message.delivery {
                    if retrying.contains(message.id), delivery == .failed || delivery == .sending {
                        status = .retrying
                    } else if delivery == .failed {
                        status = failedAgain.contains(message.id) ? .failedAgain : .failed
                    } else if !message.notDeliveredTo.isEmpty {
                        status = .notDelivered(message.notDeliveredTo)
                    } else if delivery == .waitingForAccept {
                        status = .waitingForAccept(name: acceptName, showsLine: index == lastHeld)
                    } else if index == lastOwn, !(isGroup && delivery == .read) {
                        // A group says who read it with faces, not a word (group-seen).
                        status = .delivery(delivery)
                    }
                }
                rows.append(.bubble(id, Bubble(
                    message: message, startsRun: startsRun, endsRun: endsRun,
                    showsName: isGroup && !message.isOwn && startsRun,
                    showsAvatar: isGroup && !message.isOwn && endsRun, status: status
                )))
            }
            previous = message
        }
    }

    /// Whether `next` reads as one run with `message`: the same person, both plain messages,
    /// close in time.
    static func continues(_ message: ChatMessage?, _ next: ChatMessage?) -> Bool {
        guard let message, let next, message.kind != .notice, next.kind != .notice, message.kind != .keyChange, next.kind != .keyChange
        else { return false }
        return message.sender.id == next.sender.id && message.isOwn == next.isOwn
            && next.date.timeIntervalSince(message.date) < FixedChoices.messagesGroupingSeconds
    }
}
