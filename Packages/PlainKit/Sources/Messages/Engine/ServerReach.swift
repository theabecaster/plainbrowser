import Foundation
import Network
import Synchronization

/// Whether the server is out of reach, and when it came back: what brings a waiting send
/// or settings pass forward (`MessagesEngine.serverReturned`). One for each account session.
final class ServerReach: Sendable {
    /// Taken right before a request that is tried again.
    struct Mark: Sendable, Equatable {
        fileprivate var answers = 0
        fileprivate var returns = 0
    }

    private struct State {
        var mark = Mark()
        var isLost = false
        var token: String?
    }

    private let state = Mutex(State())

    var mark: Mark { state.withLock { $0.mark } }
    /// The session's, nil once it ended.
    var token: String? {
        get { state.withLock { $0.token } }
        set { state.withLock { $0.token = newValue } }
    }
    var isLost: Bool { state.withLock { $0.isLost } }
    func hasReturned(since mark: Mark) -> Bool { state.withLock { $0.mark.returns != mark.returns } }

    /// The server answered `request`; only this session's own count. True when it was out of reach
    /// until now.
    func answered(_ request: URLRequest) -> Bool {
        state.withLock { s in
            guard let token = s.token, request.value(forHTTPHeaderField: "Authorization") == "Bearer " + token else { return false }
            s.mark.answers += 1
            guard s.isLost else { return false }
            s.isLost = false
            s.mark.returns += 1
            return true
        }
    }

    /// Another sign that it may be back: the stream opened, Plain came to the front, the path
    /// changed. Only an answer proves it, so the next one still counts.
    func returned() { state.withLock { $0.mark.returns += 1 } }

    /// A request sent at `start` got no answer. True when the server came back meanwhile. It is
    /// out of reach only when nothing else was answered either: where small requests get through
    /// and a large one does not, each answer is no news.
    func noAnswer(since start: Mark) -> Bool {
        state.withLock { s in
            if s.mark.answers == start.answers { s.isLost = true }
            return s.mark.returns != start.returns
        }
    }
}

/// The network path, as far as a waiting send cares.
struct NetworkRoute: Sendable, Equatable {
    var isUsable: Bool
    /// The interface requests go out on.
    var interface: String?

    /// Whether requests may get through now that did not on `old`. The first path seen is no
    /// change.
    func isReturn(from old: NetworkRoute?) -> Bool {
        guard let old, isUsable else { return false }
        return !old.isUsable || old.interface != interface
    }

    /// One element for each return, until the reader stops.
    static func returns() -> AsyncStream<Void> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let monitor = NWPathMonitor()
            let last = Mutex<NetworkRoute?>(nil)
            monitor.pathUpdateHandler = { @Sendable path in
                let route = NetworkRoute(isUsable: path.status == .satisfied, interface: path.availableInterfaces.first?.name)
                let isReturn = last.withLock { old in
                    defer { old = route }
                    return route.isReturn(from: old)
                }
                if isReturn { continuation.yield() }
            }
            continuation.onTermination = { _ in monitor.cancel() }
            monitor.start(queue: DispatchQueue(label: "Plain.messages.path", qos: .utility))
        }
    }
}
