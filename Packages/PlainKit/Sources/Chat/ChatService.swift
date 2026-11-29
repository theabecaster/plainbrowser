import BrowserCore
import Foundation

/// Site chat as the chat screen sees it: read a site's room, read a thread, follow it live.
///
/// `LiveChatService` talks to the server; `ScriptedChat` (Debug builds) is a fixed, in-memory
/// stand-in for UI tests and previews. `ChatServices.make()` picks one for this launch.
///
/// Errors are `ChatError`, or `CancellationError` when the caller was cancelled. Private tabs are
/// never meant to call this; if one does, the call throws `ChatError.ineligible` and nothing
/// reaches the server.
public protocol ChatService: Sendable {
    /// The room for `site` (a site key). May come from memory.
    func siteRoom(site: String, isPrivate: Bool) async throws -> ChatSiteRoom
    /// A page of thread `id`'s messages, ascending: the newest `limit` without `before`, else the
    /// `limit` just under `before`.
    func thread(id: String, before: Int?, limit: Int, isPrivate: Bool) async throws -> ChatThreadPage
    /// The open thread's live events from just after `after` (the newest `seq` on screen). Stop
    /// iterating to close the connection. See `ChatLive`.
    func liveEvents(thread id: String, after: Int, isPrivate: Bool) -> AsyncThrowingStream<ChatLiveEvent, any Error>
    /// Forgets what is kept in memory. Call on a memory warning and on Clear History and Data.
    func dropCache() async
}

extension ChatService {
    public func siteRoom(site: String) async throws -> ChatSiteRoom {
        try await siteRoom(site: site, isPrivate: false)
    }

    public func thread(id: String, before: Int? = nil) async throws -> ChatThreadPage {
        try await thread(id: id, before: before, limit: FixedChoices.chatPageSize, isPrivate: false)
    }

    public func liveEvents(thread id: String, after: Int) -> AsyncThrowingStream<ChatLiveEvent, any Error> {
        liveEvents(thread: id, after: after, isPrivate: false)
    }
}

/// The real thing: `ChatClient` for reads and `ChatLive` for the open thread, over one ephemeral
/// session.
///
/// `allowsNetwork` false (the default in an isolated test run, `TestIsolation.isActive`) makes
/// every call fail with `ChatError.offline` before anything is sent, so a test run never reaches
/// the chat server even when it builds this service.
public struct LiveChatService: ChatService {
    private let client: ChatClient
    private let live: ChatLive
    private let allowsNetwork: Bool

    public init(client: ChatClient, live: ChatLive, allowsNetwork: Bool = !TestIsolation.isActive) {
        self.client = client
        self.live = live
        self.allowsNetwork = allowsNetwork
    }

    /// The service over a new chat session and the configured server.
    public init(baseURL: URL = FixedChoices.chatBaseURL, allowsNetwork: Bool = !TestIsolation.isActive) {
        let session = ChatClient.makeSession()
        self.init(
            client: ChatClient(http: session, baseURL: baseURL),
            live: ChatLive(connector: URLSessionChatSockets(session: session), baseURL: baseURL),
            allowsNetwork: allowsNetwork
        )
    }

    public func siteRoom(site: String, isPrivate: Bool) async throws -> ChatSiteRoom {
        guard allowsNetwork else { throw ChatError.offline }
        return try await client.siteRoom(site: site, isPrivate: isPrivate)
    }

    public func thread(id: String, before: Int?, limit: Int, isPrivate: Bool) async throws -> ChatThreadPage {
        guard allowsNetwork else { throw ChatError.offline }
        return try await client.thread(id: id, before: before, limit: limit, isPrivate: isPrivate)
    }

    public func liveEvents(thread id: String, after: Int, isPrivate: Bool) -> AsyncThrowingStream<ChatLiveEvent, any Error> {
        guard allowsNetwork else {
            return AsyncThrowingStream { $0.finish(throwing: ChatError.offline) }
        }
        return live.events(thread: id, after: after, isPrivate: isPrivate)
    }

    public func dropCache() async {
        await client.dropCache()
    }
}

/// Picks this launch's chat service.
public enum ChatServices {
    /// Debug builds: chat answers from `ScriptedChat`, never the server (UI tests, screenshots).
    public static let scriptedArgument = "-PlainTestChat"

    /// `ScriptedChat` with `-PlainTestChat` in a Debug build; otherwise the live service, which
    /// sends nothing in an isolated test run (`TestIsolation`), in every build configuration.
    public static func make(
        arguments: [String] = ProcessInfo.processInfo.arguments, isolatedRun: Bool = TestIsolation.isActive
    ) -> any ChatService {
        #if DEBUG
        if arguments.contains(scriptedArgument) { return ScriptedChat() }
        #endif
        return LiveChatService(allowsNetwork: !isolatedRun)
    }
}
