import BrowserCore
import Foundation
import MessagesCore

// Abe reads every Plain Team chat (owner, 2026-12-10; docs/research/team-assistant-next.md §3).
// The notice comes first: nothing of this chat goes to Plain Team for him to read until the
// welcome that says so ("I read this chat too, and I might jump in", its mark's notice 2) has
// been on screen on this device. From then on, each question asked here, and the answer the chat
// showed, go to Plain Team, encrypted like any message: a question answered on the phone as a
// `team_log`; a question for the cloud with `"log": true` on its `team_q`, then a `team_log` with
// the answer the chat showed, the cloud's or the phone's (Plain Team keeps no answer it only
// sent: docs/privacy.md, "the answer shown"). Questions asked before stay on this phone.

extension TeamChat {
    /// The welcome's notice level that says Abe can read this chat.
    public nonisolated static let readingNotice = 2

    /// The welcome with notice `level` was on screen on this device (its cell, in the chat): the
    /// questions asked from now on are kept for Abe. Recorded in this phone's help log; never
    /// lowered.
    public func noticeShown(_ level: Int) {
        guard !isClosed, level > notice else { return }
        notice = level
        noticeAt = Date()
        save()
    }

    /// Whether this device keeps its questions for Abe now.
    public var keepsForAbe: Bool { notice >= Self.readingNotice }

    /// The notice the help log on disk recorded, merged with one shown while it was read.
    func mergeNotice(_ log: TeamLogFile) {
        guard let level = log.notice, level > notice else { return }
        notice = level
        noticeAt = log.noticeAt ?? noticeAt
    }

    /// The question of entry `asker` was asked after the notice was shown here: it is kept for Abe.
    func markLoggable(_ asker: UUID) {
        guard keepsForAbe, let shownAt = noticeAt, let i = entries.firstIndex(where: { $0.id == asker }),
              entries[i].role == .me, entries[i].date >= shownAt, entries[i].log != true
        else { return }
        entries[i].log = true
        save()
    }

    /// Whether the question of entry `asker` is kept for Abe.
    func isLogged(_ asker: UUID?) -> Bool {
        guard let asker else { return false }
        return entries.first(where: { $0.id == asker })?.log == true
    }

    /// The chat showed `answer` to the question of entry `asker`, from the phone or the cloud: both
    /// go to Plain Team for Abe when that question is kept. `asked` is the cloud question's id when
    /// it went to Plain Team first (it joins what Plain Team kept of it); otherwise the entry's own id.
    func logShown(_ answer: TeamEntry, for asker: UUID?, asked: String?) {
        guard !isClosed, isLogged(asker), let asker, let question = entries.first(where: { $0.id == asker }) else { return }
        // Blocked: nothing goes to Plain Team, the log included.
        guard !transport.isBlocked() else { return }
        let body = TeamBodies.log(
            id: asked ?? asker.uuidString.lowercased(), question: question.text, answer: answer.text, place: answer.places.first,
            at: Int(question.date.timeIntervalSince1970), questionMax: FixedChoices.teamQuestionMaxScalars,
            answerMax: FixedChoices.teamLogAnswerMaxScalars, ai: answer.ai == true
        )
        Task { _ = try? await sendNow(body) }
    }
}

extension ChatTeamMark {
    /// The byline under a message from Plain Team, from the mark the bot built and nothing else:
    /// none under anything Abe wrote (his report replies, "fixed" lines, the welcome and his own
    /// words in the chat: "No byline anywhere", owner, 2026-12-10), so a message with no label is
    /// always his; "Automatic" under the rest. An answer to a question (`team_a`) is never a
    /// message: it shows "AI" or "Automatic" (`TeamChat.merged`).
    public nonisolated static func byline(for mark: TeamMark) -> Byline? {
        switch (mark.kind, mark.by) {
        case (.chat, _), (_, .owner): nil
        default: .automatic
        }
    }

    /// The mark a message from Plain Team shows: its byline, its place card and, on a welcome, its
    /// notice.
    public nonisolated init(team mark: TeamMark) {
        self.init(
            byline: Self.byline(for: mark), places: mark.place.flatMap(HelpPlace.init(id:)).map { [$0] } ?? [], isLocal: false,
            notice: mark.kind == .welcome && mark.by == .owner ? mark.notice : nil
        )
    }
}
