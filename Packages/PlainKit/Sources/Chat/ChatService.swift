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
/// **Showing an open thread** (the contract's "load first, live beside it; subscribe, then
/// fetch"). This is the one way to do it:
///
/// 1. Load the newest page with `thread(id:)` and show it. The thread is readable from here on,
///    whatever happens to the live connection.
/// 2. Beside it, call `withSubscription(thread:)` and read `events` inside the closure, from one
///    task. Older pages load with `thread(id:before:)` as the user scrolls, and are kept.
/// 3. On every `.connected` (the first one too) and on `.resync`: load the newest page again and
///    **replace** everything retained with it, dropping older pages (they load again on scroll).
///    That repairs whatever was missed while not connected, deletions and hidden changes to old
///    messages included; the server replays nothing. Then call `caughtUp(through:)` with the
///    page's newest `seq` (0 for an empty thread), and go on reading: the live events that
///    arrived during the load are waiting and apply on top.
/// 4. Apply every other event over what is retained: a `.message` for a `seq` already there
///    replaces it, a new one is added; `.deleted` and `.hidden` change the message with that `seq`,
///    and are ignored when it isn't retained.
/// 5. `.reconnecting`: live updates are paused. Keep the thread as it is, with a quiet note, until
///    the next `.connected`.
/// 6. The stream ends after `.state(.removed)`: show the thread as removed. When it throws,
///    `.rateLimited` (the server is full) or another `ChatError`, the thread stays readable from
///    step 1 with live updates unavailable; nothing retries by itself.
/// 7. Return from the closure, or cancel its task, when the sheet is dismissed, when the thread
///    leaves the screen and when the app goes to the background; open a new scope on return. The
///    call returns only after the socket, its pings and any waits have stopped, and nothing is
///    delivered after it.
public protocol ChatService: Sendable {
    /// The room for `site` (a site key). May come from memory.
    func siteRoom(site: String, isPrivate: Bool) async throws -> ChatSiteRoom
    /// A page of thread `id`'s messages, ascending: the newest `limit` without `before`, else the
    /// `limit` just under `before`.
    func thread(id: String, before: Int?, limit: Int, isPrivate: Bool) async throws -> ChatThreadPage
    /// Follows thread `id` live for as long as `body` runs; see the recipe above. Rethrows what
    /// `body` throws; `body` runs on the caller's actor.
    func withSubscription<R>(
        thread id: String, isPrivate: Bool, isolation: isolated (any Actor)?, _ body: (ChatSubscription) async throws -> R
    ) async throws -> R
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

    public func withSubscription<R>(
        thread id: String, isPrivate: Bool = false, isolation: isolated (any Actor)? = #isolation,
        _ body: (ChatSubscription) async throws -> R
    ) async throws -> R {
        try await withSubscription(thread: id, isPrivate: isPrivate, isolation: isolation, body)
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

    public func withSubscription<R>(
        thread id: String, isPrivate: Bool, isolation: isolated (any Actor)?, _ body: (ChatSubscription) async throws -> R
    ) async throws -> R {
        guard allowsNetwork else { return try await withFailedSubscription(.offline, isolation: isolation, body) }
        return try await live.withSubscription(thread: id, isPrivate: isPrivate, isolation: isolation, body)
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
