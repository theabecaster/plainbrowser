import BrowserCore
import Foundation
import MessagesCore

// Nothing of this chat goes to Plain Team for Abe to read until the welcome that says so (its
// mark's notice 2) has been on screen on this device. From then on each question and the answer
// shown go there, encrypted like any message: one answered on the phone as a `team_log`; one for
// the cloud with `"log": true` on its `team_q`, then a `team_log` with the answer shown. Questions
// asked before stay on this phone.

extension TeamChat {
    /// The welcome's notice level that says Abe can read this chat.
    public nonisolated static let readingNotice = 2

    /// Questions asked from now on are kept for Abe. Recorded in this phone's help log; never lowered.
    public func noticeShown(_ level: Int) {
        guard !isClosed, level > notice else { return }
        notice = level
        noticeAt = Date()
        save()
    }

    public var keepsForAbe: Bool { notice >= Self.readingNotice }

    /// Merges the notice the log on disk recorded with one shown while it was read.
    func mergeNotice(_ log: TeamLogFile) {
        guard let level = log.notice, level > notice else { return }
        notice = level
        noticeAt = log.noticeAt ?? noticeAt
    }

    func markLoggable(_ asker: UUID) {
        guard keepsForAbe, let shownAt = noticeAt, let i = entries.firstIndex(where: { $0.id == asker }),
              entries[i].role == .me, entries[i].date >= shownAt, entries[i].log != true
        else { return }
        entries[i].log = true
        save()
    }

    func isLogged(_ asker: UUID?) -> Bool {
        guard let asker else { return false }
        return entries.first(where: { $0.id == asker })?.log == true
    }

    /// Sends the question of entry `asker` and `answer` to Plain Team when that question is kept.
    /// `asked` is the cloud question's id when it went there first; otherwise the entry's own id is
    /// used.
    func logShown(_ answer: TeamEntry, for asker: UUID?, asked: String?) {
        guard !isClosed, isLogged(asker), let asker, let question = entries.first(where: { $0.id == asker }) else { return }
        // Blocked: nothing goes to Plain Team, the log included.
        guard !isBlockedNow else { return }
        let body = TeamBodies.log(
            id: asked ?? asker.uuidString.lowercased(), question: question.text, answer: answer.text, place: answer.places.first,
            at: Int(question.date.timeIntervalSince1970), questionMax: FixedChoices.teamQuestionMaxScalars,
            answerMax: FixedChoices.teamLogAnswerMaxScalars, ai: answer.ai == true
        )
        Task { _ = try? await sendNow(body) }
    }
}

extension ChatTeamMark {
    /// From the mark the bot built and nothing else: a message with no label is always Abe's. An answer
    /// to a question is never a message: its label comes from `TeamChat.merged`.
    public nonisolated static func byline(for mark: TeamMark) -> Byline? {
        switch (mark.kind, mark.by) {
        case (.chat, _), (_, .owner): nil
        default: .automatic
        }
    }

    public nonisolated init(team mark: TeamMark) {
        self.init(
            byline: Self.byline(for: mark), places: mark.place.flatMap(HelpPlace.init(id:)).map { [$0] } ?? [], isLocal: false,
            notice: mark.kind == .welcome && mark.by == .owner ? mark.notice : nil
        )
    }
}
