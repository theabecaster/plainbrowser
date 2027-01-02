import BrowserCore
import Foundation

/// A conversation's history as the screen lists it: the messages, the lines between them, and what
/// each bubble shows because of its neighbors. No geometry, no UIKit.
nonisolated struct ChatTimeline: Sendable {
    nonisolated struct RowID: Hashable, Sendable {
        enum Part: UInt8, Sendable { case separator, message }
        var message: UUID
        var part: Part
    }

    nonisolated struct Bubble: Hashable, Sendable {
        var message: ChatMessage
        /// The first of a run by one person.
        var startsRun: Bool
        var endsRun: Bool
        var showsName: Bool
        var showsAvatar: Bool
        var status: Status?
    }

    nonisolated enum Status: Hashable, Sendable {
        case delivery(ChatDelivery)
        case failed
        /// Retry was tapped: "Sending…" at once, until the send settles.
        case retrying
        /// Retry was tapped and the send failed again: "Couldn't send · Try Again".
        case failedAgain
        /// Not sent, in a chat that never takes it (Plain Team's): no Retry, which could only fail again.
        case refused
        /// Sent, but not to these people yet: on every such message, not only the last.
        case notDelivered([String])
        /// Held until the other person accepts the request: the clock on every such message, and the words
        /// under the last of them (`name` is who).
        case waitingForAccept(name: String?, showsLine: Bool)
        /// On their way up: the bar, in the row "Sent" takes over.
        case uploading
        /// Waiting for an earlier upload (a chat keeps its order) or for a friend with no device to take
        /// it: under every photo, video or file that waits and the last message.
        case waitingTurn
        /// An upload that ended while the person moved the history: the bar's row stays, empty, until they
        /// let go (`ConversationViewController.mayMove`).
        case keptRow
        /// Someone's photos or videos not all here: the bar's row stands from the first frame and stays,
        /// empty, until the chat is next opened.
        case receiving(loads: Bool)
    }

    nonisolated enum Row: Hashable, Sendable {
        case separator(RowID, String)
        case notice(RowID, String)
        case bubble(RowID, Bubble)
        /// Accept while it waits, one settled line after.
        case keyChange(RowID, ChatMessage)

        var id: RowID {
            switch self {
            case .separator(let id, _), .notice(let id, _), .bubble(let id, _), .keyChange(let id, _): id
            }
        }

        var isBubble: Bool { if case .bubble = self { true } else { false } }

        var messageID: UUID? { if case .bubble(_, let bubble) = self { bubble.message.id } else { nil } }
    }

    var rows: [Row] = []

    enum FailedAction: Equatable, Sendable { case retry, delete }
    static func failedActions(takesRetries: Bool) -> [FailedAction] {
        takesRetries ? [.retry, .delete] : [.delete]
    }

    /// - Parameter now: for "Today" and "Yesterday".
    /// - Parameter retrying: messages whose Retry was just tapped; `failedAgain`: those whose Retry
    ///   failed again.
    /// - Parameter acceptName: who a held message waits for.
    /// - Parameter uploadAhead: an earlier message than `messages` has is still going up (a tail
    ///   measured alone).
    /// - Parameter keepsRow: messages whose bar's row stays when its upload ends.
    /// - Parameter waited: messages that said "Waiting to send": they say it until they are sent.
    /// - Parameter takesRetries: false in a chat that refuses every message for good (Plain Team's).
    init(
        messages: [ChatMessage], isGroup: Bool, now: Date, calendar: Calendar = .current,
        retrying: Set<UUID> = [], failedAgain: Set<UUID> = [], acceptName: String? = nil, takesRetries: Bool = true,
        uploadAhead: Bool = false, keepsRow: Set<UUID> = [], waited: Set<UUID> = []
    ) {
        guard !messages.isEmpty else { return }
        rows.reserveCapacity(messages.count + messages.count / 8)
        // The user's last message that left (or tried to) shows its state; a failed one always does.
        let lastOwn = messages.lastIndex { $0.isOwn && $0.kind == .message }
        // The last message held for an accept says so in words; the ones before it show the clock.
        let lastHeld = messages.lastIndex { $0.isOwn && $0.kind == .message && $0.delivery == .waitingForAccept && $0.notDeliveredTo.isEmpty }

        // Worked out once: two comparisons per message instead of two ICU calls.
        let nowStart = calendar.startOfDay(for: now)
        let nowYear = calendar.component(.year, from: now)
        // `MessagesDates` formats in the system time zone, so `dayLabel` holds for a whole calendar day only
        // when `calendar` uses that zone.
        let canCacheDayLabel = calendar.timeZone == TimeZone.current
        let firstInterval = calendar.dateInterval(of: .day, for: messages[0].date)
        var dayStart = firstInterval?.start.timeIntervalSinceReferenceDate ?? .infinity
        var dayEnd = firstInterval?.end.timeIntervalSinceReferenceDate ?? -.infinity
        var dayStartDate = firstInterval?.start
        var dayLabel: String? = nil
        var separated = true
        var previous: ChatMessage?
        var uploadAhead = uploadAhead

        for index in messages.indices {
            let message = messages[index]
            if separated {
                let label: String
                if canCacheDayLabel, let cached = dayLabel {
                    label = cached
                } else {
                    let built = if let dayStartDate {
                        MessagesDates.day(message.date, dayStart: dayStartDate, nowStart: nowStart, nowYear: nowYear, calendar: calendar)
                    } else {
                        MessagesDates.day(message.date, now: now, calendar: calendar)
                    }
                    if canCacheDayLabel { dayLabel = built }
                    label = built
                }
                rows.append(.separator(
                    RowID(message: message.id, part: .separator), "\(label) \(MessagesDates.time(message.date))"
                ))
            }

            // `nextSeparated` here is `separated` at `index + 1`.
            let next = index + 1 < messages.count ? messages[index + 1] : nil
            let nextSeparated: Bool
            var nextDayStart = dayStart
            var nextDayEnd = dayEnd
            var nextDayStartDate = dayStartDate
            var nextDayLabel = dayLabel
            if let next {
                let nextT = next.date.timeIntervalSinceReferenceDate
                let nextInSameDay: Bool
                if dayStartDate != nil && nextT >= dayStart && nextT < dayEnd {
                    nextInSameDay = true
                } else if let interval = calendar.dateInterval(of: .day, for: next.date) {
                    nextDayStart = interval.start.timeIntervalSinceReferenceDate
                    nextDayEnd = interval.end.timeIntervalSinceReferenceDate
                    nextDayStartDate = interval.start
                    nextInSameDay = dayStartDate != nil && nextDayStart == dayStart
                    if !nextInSameDay { nextDayLabel = nil }
                } else {
                    nextInSameDay = calendar.isDate(next.date, inSameDayAs: message.date)
                    nextDayStart = .infinity
                    nextDayEnd = -.infinity
                    nextDayStartDate = nil
                    nextDayLabel = nil
                }
                nextSeparated = !nextInSameDay || next.date.timeIntervalSince(message.date) >= FixedChoices.messagesTimeBreakSeconds
            } else {
                nextSeparated = true
            }

            let id = RowID(message: message.id, part: .message)
            switch message.kind {
            case .notice:
                rows.append(.notice(id, message.text))
            case .keyChange:
                rows.append(.keyChange(id, message))
            case .waiting, .message:
                let startsRun = separated || !Self.continues(previous, message)
                let endsRun = nextSeparated || !Self.continues(message, next)
                var status: Status?
                if message.isOwn, let delivery = message.delivery {
                    let uploads = Self.uploads(message)
                    if uploads, !message.isCovered {
                        status = uploadAhead || message.uploadWaits ? .waitingTurn : .uploading
                    } else if !takesRetries, delivery == .failed {
                        status = .refused
                    } else if retrying.contains(message.id), delivery == .failed || delivery == .sending {
                        status = .retrying
                    } else if delivery == .failed {
                        status = failedAgain.contains(message.id) ? .failedAgain : .failed
                    } else if !message.notDeliveredTo.isEmpty {
                        status = .notDelivered(message.notDeliveredTo)
                    } else if delivery == .waitingForAccept {
                        status = .waitingForAccept(name: acceptName, showsLine: index == lastHeld)
                    } else if delivery == .waitingToSend, !message.isCovered, index == lastOwn || !message.media.isEmpty || message.file != nil {
                        status = .waitingTurn
                    } else if !message.isCovered, Self.receives(message) {
                        // The user's own, sent from another phone.
                        status = .receiving(loads: true)
                    } else if index == lastOwn, delivery == .sending, uploadAhead || waited.contains(message.id), !message.isCovered {
                        status = .waitingTurn
                    } else if index == lastOwn, !(isGroup && delivery == .read) {
                        // A group says who read it with faces, not a word.
                        status = .delivery(delivery)
                    }
                    if status == nil, !message.isCovered, keepsRow.contains(message.id) { status = .keptRow }
                    if uploads { uploadAhead = true }
                } else if !message.isOwn, !message.isCovered, !message.media.isEmpty {
                    if message.media.contains(where: { $0.state == .loading }) {
                        status = .receiving(loads: true)
                    } else if message.media.contains(where: { $0.state == .remote }) {
                        status = .receiving(loads: false)
                    } else if message.media.contains(where: { $0.state == .awaited }) {
                        // Nothing is said of it yet: its line goes here, in the row kept for it, so the chat
                        // does not move when the photo starts to come.
                        status = .keptRow
                    } else if keepsRow.contains(message.id) {
                        status = .keptRow
                    }
                }
                rows.append(.bubble(id, Bubble(
                    message: message, startsRun: startsRun, endsRun: endsRun,
                    showsName: isGroup && !message.isOwn && startsRun,
                    showsAvatar: isGroup && !message.isOwn && endsRun, status: status
                )))
            }
            previous = message
            separated = nextSeparated
            dayStart = nextDayStart
            dayEnd = nextDayEnd
            dayStartDate = nextDayStartDate
            dayLabel = nextDayLabel
        }
    }

    static func uploads(_ message: ChatMessage) -> Bool {
        message.isOwn && message.delivery == .sending && (!message.media.isEmpty || message.file != nil)
    }

    /// A photo or a video of it is on its way to this phone.
    static func receives(_ message: ChatMessage) -> Bool { message.media.contains { $0.state == .loading } }

    /// All of a message's together: those here, and the ones on their way (`items`, by index), or `transfer` where only one
    /// number is known.
    static func received(_ message: ChatMessage, transfer: Double?, items: [Int: Double] = [:]) -> Double {
        guard !message.media.isEmpty else { return 0 }
        let here = message.media.count { $0.state == .ready }
        let coming = message.media.reduce(0) { $0 + ($1.state == .loading ? items[$1.index] ?? 0 : 0) }
        return min(1, (Double(here) + (items.isEmpty ? transfer ?? 0 : coming)) / Double(message.media.count))
    }

    /// The same person, both plain messages, close in time.
    static func continues(_ message: ChatMessage?, _ next: ChatMessage?) -> Bool {
        guard let message, let next, message.kind != .notice, next.kind != .notice, message.kind != .keyChange, next.kind != .keyChange
        else { return false }
        // In Plain Team's chat, Abe's words and automatic answers are two runs.
        return message.sender.id == next.sender.id && message.isOwn == next.isOwn && message.team?.byline == next.team?.byline
            && next.date.timeIntervalSince(message.date) < FixedChoices.messagesGroupingSeconds
    }
}
