#if canImport(UIKit)
import BrowserCore
import FeatureUI
import Foundation
import Messages
import MessagesCore
import Observation
import UIKit

// Plain Team's chat as the Messages interface reads it (docs/research/team-friend-design.md §2,
// §6.2, §18): which conversation it is, its help chat, and the marks on Plain Team's own messages,
// honoured only while its key is the shipped one.
extension MessagesServiceModel {
    func team(in conversation: UUID) -> TeamChat? {
        // Signed out, or another account now: every chat of the one before ends (design §10.1).
        guard let account = service.account.account?.id.lowercased(), service.account.isReady else {
            closeTeamChats()
            return nil
        }
        if let held = teamChats[conversation] {
            // A chat that ended by itself (its open was refused after a delete) is made again.
            if held.account == account, !held.chat.isClosed { return held.chat }
            closeTeamChats()
        }
        let id = Self.string(conversation)
        guard let row = service.conversations.first(where: { $0.id == id }), row.kind == .dm, let peer = row.peer,
              service.isPlainTeam(peer.id)
        else { return nil }
        let transport = ServiceTeamTransport(service: service, conversationID: id)
        let info = Bundle.main.infoDictionary
        let facts = TeamDeviceFacts(
            version: info?["CFBundleShortVersionString"] as? String ?? "1.0", build: Int(info?["CFBundleVersion"] as? String ?? "") ?? 0,
            ios: UIDevice.current.systemVersion, device: "phone-large", lang: "en"
        )
        let chat = TeamChat(
            conversation: conversation, transport: transport, facts: facts, logURL: teamLogURL(account: account), logStore: service.teamLog,
            logAfter: service.teamLogQueued, cloudHealth: teamCloudHealth, helpData: { TeamHelpResource.data() }
        )
        // Its welcome came once: a chat started again after a delete waits for none (the welcome is
        // remembered per account, since a deleted chat may leave nothing of itself behind).
        if row.previewTeamKind == .welcome { noteTeamWelcomed(account: account) }
        // One empty past the wait already (its row shows, `emptyTeamChatShows`) promises none either.
        let late = row.preview == nil && teamEmptyRowNow().timeIntervalSince(row.lastActivity) >= FixedChoices.teamWelcomeWait
        chat.expectsWelcome = !row.wasCleared && !late && !teamWelcomed(account: account)
        #if DEBUG
        DebugTouchLog.note("team chat made wasCleared=\(row.wasCleared) welcomed=\(teamWelcomed(account: account)) expectsWelcome=\(chat.expectsWelcome)")
        #endif
        teamChats[conversation] = (account, chat)
        watchTeamEntries(chat, in: conversation)
        return chat
    }

    /// Keeps `teamAsked` in step with what a held help chat holds, for as long as it is held:
    /// its log read at the open, a question asked, its close.
    private func watchTeamEntries(_ chat: TeamChat, in conversation: UUID) {
        guard teamChats[conversation]?.chat === chat else { return }
        withObservationTracking {
            _ = chat.entries
        } onChange: {
            Task { @MainActor [weak self, weak chat] in
                guard let self, let chat else { return }
                self.watchTeamEntries(chat, in: conversation)
            }
        }
        // Never inside the caller's read (the list's, a chat screen's): the list hears of it next.
        // What the chat holds when this runs, never a value read before it (they may run late).
        Task { @MainActor [weak self, weak chat] in
            guard let self, let chat, self.teamChats[conversation]?.chat === chat else { return }
            self.noteTeamAsked(!chat.isClosed && !chat.entries.isEmpty, in: conversation)
            // Before its log is read it holds nothing: what the list read of the log stays.
            if let latest = chat.latest { self.noteTeamLatest(latest, in: conversation) }
        }
    }

    func noteTeamAsked(_ asked: Bool, in conversation: UUID) {
        guard teamAsked.contains(conversation) != asked else { return }
        if asked { teamAsked.insert(conversation) } else { teamAsked.remove(conversation) }
    }

    /// Nil forgets it, and what a read under way would bring.
    func noteTeamLatest(_ latest: TeamLatestLine?, in conversation: UUID) {
        if latest == nil { teamLatestReads[conversation] = nil }
        if teamLatest[conversation] != latest { teamLatest[conversation] = latest }
    }

    func listAppears() {
        listHasShown = true
        // A read that brought nothing (the engine could not say yet) is tried again.
        for id in teamLatestReads.keys where teamLatest[id] == nil { teamLatestReads[id] = nil }
        for summary in service.conversations where summary.kind == .dm && (summary.preview != nil || !summary.wasCleared)
            && summary.peer.map({ service.isPlainTeam($0.id) }) == true {
            if let id = UUID(uuidString: summary.id) { readTeamLatest(id) }
        }
    }

    /// Whether an empty Plain Team chat made at `date` has its row: once its hello would have come
    /// (`teamWelcomeWait`). A new account's row so comes with its hello, never empty first; a hello
    /// later than that fills the same row. Until then one wait redraws the list.
    func emptyTeamChatShows(_ conversation: UUID, since date: Date) -> Bool {
        _ = teamEmptyRowTick
        let wait = FixedChoices.teamWelcomeWait
        let left = wait - teamEmptyRowNow().timeIntervalSince(date)
        guard left > 0, !teamEmptyRowsDue.contains(conversation) else { return true }
        if teamEmptyRowWaits[conversation] == nil {
            teamEmptyRowWaits[conversation] = Task { [weak self] in
                // A clock set back never makes the wait longer than one.
                try? await Task.sleep(for: .seconds(min(left, wait)))
                self?.teamEmptyRowWaits[conversation] = nil
                self?.teamEmptyRowsDue.insert(conversation)
                self?.teamEmptyRowTick += 1
            }
        }
        return false
    }

    /// Reads the newest words of a help chat not opened in this run from its log, off the main
    /// thread, once it brought them; opening the chat takes over from there.
    func readTeamLatest(_ conversation: UUID) {
        guard teamChats[conversation] == nil, teamLatestReads[conversation] == nil, service.account.isReady,
              let account = service.account.account?.id.lowercased(), let url = teamLogURL(account: account)
        else { return }
        let read = UUID()
        teamLatestReads[conversation] = read
        teamLatestAccount = account
        let log = service.teamLog, turn = log.account, queued = service.teamLogQueued
        Task { [weak self] in
            let latest = await Task.detached(priority: .userInitiated) { () -> TeamLatestLine? in
                await queued?.value
                return await log.peek(url, account: turn).flatMap(TeamLatestLine.init(log:))
            }.value
            // The chat opened, was deleted or its account left meanwhile: nothing from before.
            guard let self, let latest, self.teamLatestReads[conversation] == read, self.teamChats[conversation] == nil else { return }
            self.noteTeamLatest(latest, in: conversation)
        }
    }

    /// Plain Team's chat started again after a delete, with no message yet: its help log, which
    /// may hold questions asked before a relaunch, is read by starting its chat, as an open would,
    /// so the row lists with them. Never inside the list's read; once per chat and run.
    func startTeamChatForList(_ conversation: UUID) {
        guard teamChats[conversation] == nil, service.account.isReady, teamStartedForList.insert(conversation).inserted else { return }
        Task { @MainActor [weak self] in
            // Not made (the account changed meanwhile): the list's next read tries again.
            guard let self, self.team(in: conversation) == nil else { return }
            self.teamStartedForList.remove(conversation)
        }
    }

    /// Whether this account has seen Plain Team's welcome on this phone (a message it marked
    /// `welcome`): a chat started again after a delete then waits for none.
    func teamWelcomed(account: String) -> Bool { defaults.bool(forKey: Self.teamWelcomedKey(account)) }

    func noteTeamWelcomed(account: String) {
        guard !teamWelcomed(account: account) else { return }
        defaults.set(true, forKey: Self.teamWelcomedKey(account))
    }

    nonisolated static func teamWelcomedKey(_ account: String) -> String { "messages.plainTeam.welcomed.\(account)" }

    /// The help log's file for an account: inside Messages' folder, so leaving the account erases it.
    func teamLogURL(account: String) -> URL? { service.teamHelpLogURL(account: account) }

    /// Closes the help chats holding these leases on the log (an erase ended them); nil: all.
    func closeTeamChats(leases: Set<Int>? = nil) {
        for (conversation, held) in teamChats where leases?.contains(held.chat.logLease) ?? true {
            held.chat.close()
            teamChats[conversation] = nil
            noteTeamAsked(false, in: conversation)
            // Ended (a delete, a sign-out): the list may start it again when it lists empty.
            teamStartedForList.remove(conversation)
        }
        // What the list read of a log goes with it, also for a chat still opening: only the words a
        // chat left open holds stay.
        teamLatestReads = [:]
        let left = teamChats.compactMapValues(\.chat.latest)
        if teamLatest != left { teamLatest = left }
    }

    /// Plain Team's own messages with their marks: nothing under anything Abe wrote, "Automatic"
    /// or "AI" under the rest, whatever the trust (lead, 2026-12-16: the label never depends on
    /// it). Cards, places and actions only while its key is the shipped one (§6.2). Not trusted:
    /// nothing reads as Abe's: the chat ends with the app's changed-key notice for it
    /// (`untrustedNotice`). A "fixed" line waits until this build has the fix.
    func plainTeamMessages(_ messages: [ChatMessage], items: [MessageItem]) -> [ChatMessage] {
        // A change in the chat reads the key again (at most every 2 s): a key that changed while
        // the chat is open takes its cards away.
        for held in teamChats.values { Task { _ = await held.chat.recheckTrust() } }
        let build = Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "") ?? 0
        let marks = Dictionary(items.compactMap { item in item.team.flatMap { mark in UUID(uuidString: item.id).map { ($0, mark) } } },
                               uniquingKeysWith: { a, _ in a })
        let untrusted = service.plainTeamTrust == false
        return messages.compactMap { message in
            guard let mark = marks[message.id] else {
                // No mark at all: Plain Team's words that would read as Abe's. Not trusted, they
                // say so.
                guard untrusted, !message.isOwn, message.kind == .message else { return message }
                var message = message
                message.team = ChatTeamMark(byline: .notVerified, isLocal: false)
                return message
            }
            if mark.kind == .fixed, let fixedIn = mark.fixedIn, build < fixedIn { return nil }
            var message = message
            // The welcome in the app's language, from this build's help (owner, 2026-12-16).
            if mark.kind == .welcome, let account = service.account.account?.id.lowercased() { noteTeamWelcomed(account: account) }
            if mark.kind == .welcome, message.kind == .message {
                message.text = Self.shownWelcome(
                    message.text, isWelcome: true, trusted: service.plainTeamTrust == true, language: teamLanguage, welcomes: teamWelcomes
                )
            }
            // The byline and the notice come from the bot's mark only (TeamChat+Log.swift).
            var shown = ChatTeamMark(team: mark)
            // Cards, places and actions only while the key is the shipped one, as this phone
            // stored it; the label always.
            if service.plainTeamTrust != true {
                // Not trusted: a message that would carry no label (Abe's) says it is not verified.
                shown = ChatTeamMark(byline: shown.byline ?? (untrusted ? .notVerified : nil), isLocal: false)
            }
            message.team = shown
            return message
        }
    }

    /// Not trusted (Plain Team's key is not the one the app ships): the chat ends with the app's
    /// own changed-key notice, quiet, "Plain Team's key changed." and the existing line that says
    /// it can't be reached safely, so nothing in it reads as Abe's (lead, 2026-12-16). No Check
    /// Code: no code settles a key the app does not ship. Nil while trusted or not known.
    func untrustedNotice(in messages: [ChatMessage], plainTeam: ChatPerson) -> ChatMessage? {
        guard service.plainTeamTrust == false else { return nil }
        var notice = ChatMessage(
            id: Self.untrustedNoticeID, kind: .keyChange, sender: plainTeam, isOwn: false, text: "",
            date: (messages.last?.date ?? Date()).addingTimeInterval(0.001)
        )
        notice.keyChange = ChatKeyChange(isPending: false, isQuiet: true, reason: HelpLine.cantReach.fallback)
        return notice
    }

    /// One id for the notice, so it stays one row as the chat changes.
    static let untrustedNoticeID = UUID(uuidString: "5E1F0000-7EA4-4000-8000-0000000000A1")!
}

/// The service as Plain Team's chat reaches it.
@MainActor
final class ServiceTeamTransport: TeamChatTransport {
    private let service: MessagesService
    private let conversationID: String
    var onAnswer: (@MainActor (TeamAnswer) -> Void)?

    init(service: MessagesService, conversationID: String) {
        self.service = service
        self.conversationID = conversationID
        service.onTeamAnswer = { [weak self] answer in self?.onAnswer?(answer) }
    }

    func isTrusted() async -> Bool { await service.plainTeamTrusted() }
    func assistOffer() async -> TeamAssistOffer? { await service.teamAssist() }
    func send(_ body: Data, clientID: String?, stillWanted: @escaping @MainActor () -> Bool) async throws -> String {
        // Blocked: nothing goes to Plain Team, whatever asks (a question, its log, a consent word,
        // a device card, a report): one gate for every body (Codex, 2026-12-16).
        guard !isBlocked() else { throw MessagesError.notAllowed }
        return try await service.sendTeamBody(body, conversationID: conversationID, clientID: clientID, stillWanted: stillWanted)
    }
    func states(_ ids: [String]) async -> [String: TeamSendState] { await service.teamSendStates(ids) }
    func trustNow() -> Bool? { service.plainTeamTrust }
    func cachedOffer() -> TeamAssistOffer?? { service.lastTeamAssist }
    func isOffline() -> Bool { service.connection == .offline }
    func isBlocked() -> Bool {
        guard let id = service.plainTeamAnchor?.accountID.lowercased() else { return false }
        return service.blockedAccountIDs.contains { $0.lowercased() == id }
    }
}
#endif
