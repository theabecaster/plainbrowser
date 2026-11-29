import BrowserCore
import Foundation

/// Site chat as the chat screen sees it: read a site's room, read a thread, follow it live.
///
/// `LiveChatService` talks to the server; `ScriptedChat` (Debug builds) is a fixed, in-memory
/// stand-in for UI tests and previews that follows the same rules. `ChatServices.make()` picks
/// one for this launch.
///
/// Errors are `ChatError`, or `CancellationError` when the caller was cancelled. Private tabs are
/// never meant to call this; if one does, the call fails with `ChatError.ineligible` and nothing
/// reaches the server.
///
/// **Consuming an open thread (subscribe, then fetch).** This is the one way to show a thread:
///
/// 1. `subscribe(thread:)` first, and read `events` from one task.
/// 2. On `.connected` (first time and after every reconnect) and on `.resync`, load the newest page
///    with `thread(id:)` and merge it by `seq`: a message the page has replaces the one on screen.
///    That repairs whatever happened while the screen wasn't connected, deletions and hidden
///    changes included. The server replays nothing.
/// 3. Then call `caughtUp(through:)` with the page's newest `seq` (0 for an empty thread).
/// 4. Apply every other event as it comes, over whatever the screen has, the page included: a
///    `.message` for a `seq` already on screen replaces it; `.deleted` and `.hidden` change the
///    message with that `seq`, and are ignored when it isn't on screen.
/// 5. `.reconnecting` means live updates are paused: keep showing the thread, with a quiet note,
///    until the next `.connected`.
/// 6. The stream ends after `.state(.removed)`, or throws: `.rateLimited` means the server is full
///    (show the thread without live updates), the others that the thread can't be followed.
/// 7. `cancel()` the subscription when the sheet is dismissed, when the thread leaves the screen
///    and when the app goes to the background; subscribe again on return. Dropping it cancels it
///    too, but breaking out of the loop alone does not.
public protocol ChatService: Sendable {
    /// The room for `site` (a site key). May come from memory.
    func siteRoom(site: String, isPrivate: Bool) async throws -> ChatSiteRoom
    /// A page of thread `id`'s messages, ascending: the newest `limit` without `before`, else the
    /// `limit` just under `before`.
    func thread(id: String, before: Int?, limit: Int, isPrivate: Bool) async throws -> ChatThreadPage
    /// Starts following thread `id` live. See the consumption contract above.
    func subscribe(thread id: String, isPrivate: Bool) -> ChatSubscription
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

    public func subscribe(thread id: String) -> ChatSubscription {
        subscribe(thread: id, isPrivate: false)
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
            client: ChatClient(http: URLSessionChatHTTP(session: session), baseURL: baseURL),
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

    public func subscribe(thread id: String, isPrivate: Bool) -> ChatSubscription {
        guard allowsNetwork else { return .failed(.offline) }
        return live.subscribe(thread: id, isPrivate: isPrivate)
    }

    public func dropCache() async {
        await client.dropCache()
    }
}

/// Picks this launch's chat service.
public enum ChatServices {
    /// Debug builds: chat answers from `ScriptedChat`, never the server (UI tests, screenshots).
    /// Release builds ignore it.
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
