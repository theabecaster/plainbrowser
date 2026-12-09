#if canImport(UIKit)
import BrowserCore
import FeatureUI
import Foundation
import Messages
import MessagesCore

// Plain Team's chat as the Messages interface reads it (docs/research/team-friend-design.md §2,
// §6.2, §18): which conversation it is, its help chat, and the marks on Plain Team's own messages,
// honoured only while its key is the shipped one.
extension MessagesServiceModel {
    func team(in conversation: UUID) -> TeamChat? {
        if let chat = teamChats[conversation] { return chat }
        let id = Self.string(conversation)
        guard let row = service.conversations.first(where: { $0.id == id }), row.kind == .dm, let peer = row.peer,
              service.isPlainTeam(peer.id), let account = service.account.account
        else { return nil }
        let transport = ServiceTeamTransport(service: service, conversationID: id)
        let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appending(path: "PlainTeam", directoryHint: .isDirectory)
        let chat = TeamChat(
            conversation: conversation, transport: transport,
            facts: TeamDeviceFacts(version: "", build: 0, ios: "", device: "phone-large", lang: "en"),
            logURL: folder?.appending(path: "\(account.id.lowercased()).json"), helpData: { TeamHelpResource.data() }
        )
        teamChats[conversation] = chat
        Task { [weak self] in
            let trusted = await self?.service.plainTeamTrusted() ?? false
            if self?.plainTeamTrusted != trusted { self?.plainTeamTrusted = trusted }
        }
        return chat
    }

    /// Plain Team's own messages with their marks: "Abe" under his words, "Automatic" under the
    /// rest, its place cards. Only while its key is the shipped one; otherwise plain text with no
    /// card and no byline (fail closed, §6.2). A "fixed" line waits until this build has the fix.
    func plainTeamMessages(_ messages: [ChatMessage], items: [MessageItem]) -> [ChatMessage] {
        let build = Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "") ?? 0
        let marks = Dictionary(items.compactMap { item in item.team.flatMap { mark in UUID(uuidString: item.id).map { ($0, mark) } } },
                               uniquingKeysWith: { a, _ in a })
        return messages.compactMap { message in
            guard let mark = marks[message.id] else { return message }
            if mark.kind == .fixed, let fixedIn = mark.fixedIn, build < fixedIn { return nil }
            guard plainTeamTrusted else { return message }
            var message = message
            message.team = ChatTeamMark(
                byline: mark.by == .owner ? .abe : .automatic, places: mark.place.flatMap(HelpPlace.init(id:)).map { [$0] } ?? [], isLocal: false
            )
            return message
        }
    }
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
    func assistProvider() async -> String? { await service.teamAssistProvider() }
    func send(_ body: Data) async throws -> String { try await service.sendTeamBody(body, conversationID: conversationID) }
    func pending(_ ids: [String]) async -> Set<String> { await service.pendingTeamSends(ids) }
}
#endif
