import Foundation
import Network
import Observation

/// The phone's network path: the app's one watcher, for Messages' connection line ("You're
/// offline." only when there is no network; with one, a gone connection means the server can't be
/// reached) and for what waits on the connection coming back (the banned Passport's
/// acknowledgment).
@Observable
@MainActor
public final class NetworkPath {
    public enum State: Sendable { case unknown, online, offline, cellularOff }

    public static let shared = NetworkPath()

    public private(set) var state = State.unknown
    /// A path that may carry a request: online, or not known yet (no answer is not "offline").
    /// Read in a view's body, it is observed.
    public var isUsable: Bool { state == .online || state == .unknown }
    /// Online where a large load costs nobody anything: not cellular, not a phone's hotspot (iOS
    /// calls both expensive), not Low Data Mode.
    public private(set) var isFree = false
    @ObservationIgnored private let monitor = NWPathMonitor()
    @ObservationIgnored private var waiters: [UUID: CheckedContinuation<Bool, Never>] = [:]

    private init() {
        // On a queue of its own: the handler is @Sendable and hops to the main actor.
        monitor.pathUpdateHandler = { @Sendable [weak self] path in
            let state: State = path.status == .satisfied ? .online
                : path.unsatisfiedReason == .cellularDenied ? .cellularOff : .offline
            let free = path.status == .satisfied && !path.isExpensive && !path.isConstrained
            Task { @MainActor in self?.update(state, free: free) }
        }
        monitor.start(queue: DispatchQueue(label: "Plain.path", qos: .utility))
    }

    private func update(_ new: State, free: Bool) {
        if isFree != free { isFree = free }
        guard state != new else { return }
        let back = new == .online && (state == .offline || state == .cellularOff)
        state = new
        guard back else { return }
        let all = waiters
        waiters = [:]
        for continuation in all.values { continuation.resume(returning: true) }
    }

    /// Returns true once the network comes back after being gone (a usable path after an
    /// unusable one, the change seen after this call); false when cancelled. A path that stays
    /// usable never returns: a server that can't be reached is asked again at the next activation.
    public func returns() async -> Bool {
        guard !Task.isCancelled else { return false }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { waiters[id] = $0 }
        } onCancel: {
            Task { @MainActor [weak self] in self?.waiters.removeValue(forKey: id)?.resume(returning: false) }
        }
    }
}
