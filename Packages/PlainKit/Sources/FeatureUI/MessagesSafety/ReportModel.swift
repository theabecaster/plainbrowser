import BrowserCore
import DesignSystem
import Foundation
import Messages
import MessagesCore
import Observation
import PerfSignposts

/// docs/messages-moderation.md §5, §12.
@Observable
public final class ReportModel {
    public enum Phase: Equatable {
        case loading
        case loadFailed
        /// Nothing this device received from them can be reported: Block is the way.
        case empty
        case ready
        case sending
        /// `queued`: no network; the report sends by itself later.
        case done(queued: Bool)
        /// The daily limit (moderation §5.2 step 4).
        case limited
        case failed
    }

    public let target: ReportTarget
    /// What a People Nearby row showed, which goes whatever is chosen. Nil for any other target.
    public let profile: ReportedProfile?
    public private(set) var phase: Phase = .loading
    public private(set) var candidates: [MessageItem] = []
    /// Exactly as the sheet lists them.
    @ObservationIgnored private var answers: [ReportedAnswer] = []
    /// The thread's newest seq when the sheet loaded: the report sends nothing newer.
    private var seenThroughSeq: Int64?
    public private(set) var selection = ReportSelection(candidates: [], chosen: [])
    public var category: ReportCategory?
    public var note = ""
    public var alsoBlock = false
    public private(set) var blocked = false
    /// The report went, the block asked for with it did not: the done screen offers Block again.
    public private(set) var blockFailed = false

    @ObservationIgnored private let engine: any MessagesSafetyEngine
    /// Read again for what is hidden (`hiddenNow`).
    @ObservationIgnored private var thread: MessagesThread?
    @ObservationIgnored private let now: () -> Date
    /// The account was banned: the caller shows the notice (moderation §7.4).
    @ObservationIgnored var onBanned: (Int?) -> Void = { _ in }

    public init(target: ReportTarget, engine: any MessagesSafetyEngine, now: @escaping () -> Date = Date.init) {
        self.target = target
        profile = target.profile
        self.engine = engine
        self.now = now
    }

    public var person: Friend? {
        let ids = selection.reportedAccountIDs
        if let friend = target.person, ids.isEmpty || ids == [friend.id] { return friend }
        guard ids.count == 1 else { return nil }
        return candidates.first { $0.sender.accountID == ids[0] }?.sender.person
    }

    public var canSend: Bool { (phase == .ready || phase == .failed) && category != nil && (!selection.chosen.isEmpty || profile != nil) }

    public var sent: [MessageItem] {
        let ids = Set(selection.sent)
        return candidates.filter { ids.contains($0.id) }
    }

    public func load() async {
        let state = Signposts.signposter.beginInterval(Signposts.messagesReportOpen)
        defer { Signposts.signposter.endInterval(Signposts.messagesReportOpen, state) }
        guard let conversationID = target.conversationID else {
            // A stranger nearby: their profile is the report.
            phase = profile == nil ? .empty : .ready
            return
        }
        phase = .loading
        let thread = engine.thread(for: conversationID)
        self.thread = thread
        // A report opened from a profile may come before the thread's first window. The wait ends with the
        // sheet or after 15 s.
        for _ in 0..<300 where !thread.isLoaded {
            guard (try? await Task.sleep(for: .milliseconds(50))) != nil else { return }
        }
        guard thread.isLoaded else {
            phase = .loadFailed
            return
        }
        // A reaction is a line of its own, its emoji the words, at the time it was sent.
        var reaction: MessageItem?
        if case .reaction(let conversation, let message, let author, let reactor, let emoji) = target {
            let id = ReportedReactionID.make(messageID: message, authorID: author, reactorID: reactor.id, emoji: emoji)
            if let parts = ReportedReactionID.parse(id), let sentAt = await engine.reportableReaction(parts, conversationID: conversation) {
                guard !Task.isCancelled else { return }
                reaction = MessageItem(
                    id: id, conversationID: conversation,
                    sender: .init(accountID: reactor.id, handle: reactor.handle, name: reactor.name, isMe: false), sentAt: sentAt, content: .text(emoji)
                )
            }
        }
        // Read before the snapshot below, so nothing lands between the snapshot and the list it makes.
        let lines = thread.messages.contains { $0.isGroupLine } ? await engine.reportableNoticeIDs(in: conversationID) : []
        // Plain Team's answers are in its chat's help log, not in the thread.
        let team = engine.conversations.first { $0.id == conversationID }?.peer
        let shown = team == nil ? [] : await engine.teamAnswers(in: conversationID)
        guard !Task.isCancelled else { return }
        let date = now()
        // Only what this sheet showed is sent: an edit landing while it is open stays out.
        seenThroughSeq = thread.latestSeq
        // The sheet would show what a cover hides (docs/state-rules.md, "Messages: hidden messages").
        // Unhide it first to report it.
        let hidden = engine.hiddenIDs(in: conversationID, among: thread.messages)
        candidates = Self.reportable(thread.messages, hidden: hidden, groupLines: lines, now: date)
        answers = shown
        if let team { candidates += shown.map { $0.item(in: conversationID, from: team) }.filter { $0.isReportable(now: date) } }
        if let reaction { candidates.append(reaction) }
        if reaction != nil || !shown.isEmpty {
            candidates.sort { ($0.sentAt, $0.id) < ($1.sentAt, $1.id) }
        }
        let first: String? = switch target {
        case .message(let m): candidates.contains { $0.id == m.id } ? m.id : nil
        case .conversation: candidates.last?.id
        case .person(let f), .nearby(let f): candidates.last { $0.sender.accountID == f.id }?.id
        case .reaction: reaction?.id
        }
        selection = ReportSelection(
            candidates: candidates.map {
                ReportCandidate(id: $0.id, senderID: $0.sender.accountID, sentAt: $0.sentAt, items: 1 + $0.editCount)
            },
            chosen: first.map { [$0] } ?? [], keepsOne: profile == nil
        )
        phase = selection.chosen.isEmpty && profile == nil ? .empty : .ready
    }

    /// `hidden`: ids lowercased. `groupLines`: the group's lines whose envelope is kept.
    static func reportable(_ messages: [MessageItem], hidden: Set<String>, groupLines: Set<String>, now: Date) -> [MessageItem] {
        messages.filter { $0.isReportable(now: now) && !hidden.contains($0.id.lowercased()) && (!$0.isGroupLine || groupLines.contains($0.id)) }
    }

    /// Read live: a message hidden while the sheet is open leaves it. Ids lowercased.
    public var hiddenNow: Set<String> {
        guard let thread, let conversationID = target.conversationID else { return [] }
        return engine.hiddenIDs(in: conversationID, among: thread.messages)
    }

    public func dropHidden() {
        let hidden = hiddenNow
        guard candidates.contains(where: { hidden.contains($0.id.lowercased()) }) else { return }
        candidates.removeAll { hidden.contains($0.id.lowercased()) }
        selection = ReportSelection(
            candidates: candidates.map {
                ReportCandidate(id: $0.id, senderID: $0.sender.accountID, sentAt: $0.sentAt, items: 1 + $0.editCount)
            },
            chosen: selection.chosen.filter { !hidden.contains($0.lowercased()) }, keepsOne: profile == nil
        )
        if selection.chosen.isEmpty, profile == nil, phase == .ready || phase == .failed { phase = .empty }
    }

    public func toggle(_ id: String) {
        guard phase == .ready || phase == .failed else { return }
        if selection.toggle(id) != nil {
            Haptic.nothingThere.play()
        } else {
            Haptic.selection.play()
        }
        if phase == .failed { phase = .ready }
    }

    public func send() async {
        // Judged again at the tap: nothing hidden since goes.
        dropHidden()
        guard canSend, let category else { return }
        phase = .sending
        let state = Signposts.signposter.beginInterval(Signposts.messagesReportSend)
        defer { Signposts.signposter.endInterval(Signposts.messagesReportSend, state) }
        // A profile names exactly its person (moderation §5.1).
        let reported = profile != nil ? target.person.map { [$0.id] } ?? [] : selection.reportedAccountIDs
        let going = Set(selection.sent)
        do {
            let sent = try await engine.report(
                conversationID: target.conversationID ?? "", category: category.rawValue, note: ReportNote.normalize(note),
                reportedAccountIDs: reported, chosenMessageIDs: selection.chosen, contextMessageIDs: selection.context,
                seenThroughSeq: seenThroughSeq, profile: profile, answers: answers.filter { going.contains($0.id) }
            )
            // The report is safe on the device by now: a failed block is said on the done screen, and the
            // report is never sent twice.
            guard await blockAlong() else { return }
            Haptic.success.play()
            phase = .done(queued: !sent)
        } catch MessagesError.rateLimited {
            // Over the daily limit the report is not kept, but the block asked for with it still happens.
            Haptic.failed.play()
            guard await blockAlong() else { return }
            phase = .limited
        } catch MessagesError.banned {
            phase = .ready
            await banned()
        } catch {
            Haptic.failed.play()
            phase = .failed
        }
    }

    /// False when the account turned out banned.
    private func blockAlong() async -> Bool {
        guard alsoBlock, let person, !person.isBlocked, !blocked else { return true }
        do {
            try await engine.block(accountID: person.id)
            blocked = true
        } catch MessagesError.banned {
            await banned()
            return false
        } catch {
            blockFailed = true
        }
        return true
    }

    public func block() async -> Bool {
        guard let person, !blocked else { return false }
        let state = Signposts.signposter.beginInterval(Signposts.messagesBlock)
        defer { Signposts.signposter.endInterval(Signposts.messagesBlock, state) }
        do {
            try await engine.block(accountID: person.id)
            blocked = true
            blockFailed = false
            Haptic.success.play()
            return true
        } catch MessagesError.banned {
            await banned()
            return false
        } catch {
            blockFailed = true
            Haptic.failed.play()
            return false
        }
    }

    private func banned() async {
        onBanned(try? await engine.banRule())
    }
}
