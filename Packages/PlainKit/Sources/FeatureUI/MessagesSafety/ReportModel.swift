import BrowserCore
import DesignSystem
import Foundation
import Messages
import Observation
import PerfSignposts

/// The report sheet's state (docs/messages-moderation.md §5, §12): the messages that can go, the
/// reporter's choice among them, the category, the note, and Send's outcome.
@Observable
public final class ReportModel {
    public enum Phase: Equatable {
        case loading
        /// Nothing this device received from them can be reported: Block is the way.
        case empty
        case ready
        case sending
        /// `queued`: no network; the report sends by itself later.
        case done(queued: Bool)
        /// Over the daily limit (moderation §5.2 step 4).
        case limited
        case failed
    }

    public let target: ReportTarget
    public private(set) var phase: Phase = .loading
    /// The messages that can go, oldest first.
    public private(set) var candidates: [MessageItem] = []
    public private(set) var selection = ReportSelection(candidates: [], chosen: [])
    public var category: ReportCategory?
    public var note = ""
    /// Block the one reported person once the report is sent.
    public var alsoBlock = false
    /// Set once Block has gone through from this sheet.
    public private(set) var blocked = false

    @ObservationIgnored private let engine: any MessagesSafetyEngine
    @ObservationIgnored private let now: () -> Date
    /// The account was banned: the caller shows the notice (moderation §7.4).
    @ObservationIgnored var onBanned: (Int?) -> Void = { _ in }

    public init(target: ReportTarget, engine: any MessagesSafetyEngine, now: @escaping () -> Date = Date.init) {
        self.target = target
        self.engine = engine
        self.now = now
    }

    /// The person a report names when it names one, for Block.
    public var person: Friend? {
        let ids = selection.reportedAccountIDs
        if case .person(let friend) = target, ids.isEmpty || ids == [friend.id] { return friend }
        guard ids.count == 1 else { return nil }
        return candidates.first { $0.sender.accountID == ids[0] }?.sender.person
    }

    public var canSend: Bool { phase == .ready && category != nil && !selection.chosen.isEmpty }

    /// The messages the preview lists: exactly the ones that go.
    public var sent: [MessageItem] {
        let ids = Set(selection.sent)
        return candidates.filter { ids.contains($0.id) }
    }

    /// Reads the conversation's loaded window and picks the first chosen message.
    public func load() async {
        let state = Signposts.signposter.beginInterval(Signposts.messagesReportOpen)
        defer { Signposts.signposter.endInterval(Signposts.messagesReportOpen, state) }
        guard let conversationID = target.conversationID else {
            phase = .empty
            return
        }
        let thread = engine.thread(for: conversationID)
        // The thread reads its first window at once; a report opened from a profile may come
        // before it. Bounded: an empty conversation reads as empty.
        for _ in 0..<40 where !thread.isLoaded { try? await Task.sleep(for: .milliseconds(50)) }
        let date = now()
        candidates = thread.messages.filter { $0.isReportable(now: date) }
        let first: String? = switch target {
        case .message(let m): candidates.contains { $0.id == m.id } ? m.id : nil
        case .conversation: candidates.last?.id
        case .person(let f): candidates.last { $0.sender.accountID == f.id }?.id
        }
        selection = ReportSelection(
            candidates: candidates.map { ReportCandidate(id: $0.id, senderID: $0.sender.accountID, sentAt: $0.sentAt) },
            chosen: first.map { [$0] } ?? []
        )
        phase = selection.chosen.isEmpty ? .empty : .ready
    }

    /// Chooses or unchooses a message; a refusal answers with a bump.
    public func toggle(_ id: String) {
        guard phase == .ready || phase == .failed else { return }
        if selection.toggle(id) != nil {
            Haptic.nothingThere.play()
        } else {
            Haptic.selection.play()
        }
        if phase == .failed { phase = .ready }
    }

    /// Sends the report, then blocks if asked. True when the sheet should close.
    public func send() async {
        guard canSend, let category else { return }
        phase = .sending
        let state = Signposts.signposter.beginInterval(Signposts.messagesReportSend)
        defer { Signposts.signposter.endInterval(Signposts.messagesReportSend, state) }
        let reported = selection.reportedAccountIDs
        do {
            let sent = try await engine.report(
                conversationID: target.conversationID ?? "", category: category.rawValue, note: ReportNote.normalize(note),
                reportedAccountIDs: reported, chosenMessageIDs: selection.chosen, contextMessageIDs: selection.context
            )
            if alsoBlock, let person, !person.isBlocked {
                // The report is safe on the device by now; a failed block is said in place of
                // nothing: the person can still be blocked from their profile.
                if (try? await engine.block(accountID: person.id)) != nil { blocked = true }
            }
            Haptic.success.play()
            phase = .done(queued: !sent)
        } catch MessagesError.rateLimited {
            Haptic.failed.play()
            phase = .limited
        } catch MessagesError.banned {
            phase = .ready
            onBanned(try? await engine.banRule())
        } catch {
            Haptic.failed.play()
            phase = .failed
        }
    }

    /// Block from the sheet, while a report can't go (none to send, or over the limit).
    public func block() async -> Bool {
        guard let person, !blocked else { return false }
        let state = Signposts.signposter.beginInterval(Signposts.messagesBlock)
        defer { Signposts.signposter.endInterval(Signposts.messagesBlock, state) }
        do {
            try await engine.block(accountID: person.id)
            blocked = true
            Haptic.success.play()
            return true
        } catch {
            Haptic.failed.play()
            return false
        }
    }
}
