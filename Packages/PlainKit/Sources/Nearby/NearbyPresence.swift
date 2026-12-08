import BrowserCore
import Foundation
import Observation

/// Who People Nearby shows near this phone right now, for the marks in a conversation
/// (docs/research/nearby.md, "In a conversation"). A mirror of the running `NearbySession`'s list,
/// never a second source: the session owns who is near and feeds this one. Nothing here is
/// stored, sent or written into a message; when the session closes it empties at once.
///
/// Settled so a mark never flickers: someone shows once they have been on the list for
/// `nearbyMarkAppearDelay`, and goes once they have been off it for `nearbyMarkLeaveDelay`.
@MainActor
@Observable
public final class NearbyPresence {
    /// The app's one mirror: the Passport's session feeds it, conversations read it.
    public static let shared = NearbyPresence()

    /// Account ids (lowercased) near this phone now, settled.
    public private(set) var near: Set<String> = []

    @ObservationIgnored private let now: @MainActor () -> TimeInterval
    @ObservationIgnored private let runsTimer: Bool
    /// On the session's list, not shown yet: since when.
    @ObservationIgnored private var arriving: [String: TimeInterval] = [:]
    /// Shown, off the session's list: since when.
    @ObservationIgnored private var leaving: [String: TimeInterval] = [:]
    @ObservationIgnored private var timer: Task<Void, Never>?

    /// - Parameters:
    ///   - now: monotonic seconds (tests drive their own).
    ///   - runsTimer: false in tests, which call `settle()` themselves.
    public init(now: (@MainActor () -> TimeInterval)? = nil, runsTimer: Bool = true) {
        self.now = now ?? { ProcessInfo.processInfo.systemUptime }
        self.runsTimer = runsTimer
    }

    isolated deinit {
        timer?.cancel()
    }

    /// The session's list changed, or it opened or closed. Closed empties everything at once:
    /// nothing lingers once People Nearby stops.
    public func update(_ live: Set<String>, isOpen: Bool) {
        guard isOpen else {
            timer?.cancel()
            timer = nil
            arriving = [:]
            leaving = [:]
            if !near.isEmpty { near = [] }
            return
        }
        let live = Set(live.map { $0.lowercased() })
        let t = now()
        for id in live {
            leaving[id] = nil
            if !near.contains(id), arriving[id] == nil { arriving[id] = t }
        }
        // Someone who came and went before showing never shows.
        for id in arriving.keys where !live.contains(id) { arriving[id] = nil }
        for id in near where !live.contains(id) && leaving[id] == nil { leaving[id] = t }
        settle()
    }

    /// Moves whoever has waited long enough, and waits for the next one.
    public func settle() {
        let t = now()
        var next = near
        for (id, since) in arriving where t - since >= FixedChoices.nearbyMarkAppearDelay {
            next.insert(id)
            arriving[id] = nil
        }
        for (id, since) in leaving where t - since >= FixedChoices.nearbyMarkLeaveDelay {
            next.remove(id)
            leaving[id] = nil
        }
        if next != near { near = next }
        schedule(from: t)
    }

    private func schedule(from t: TimeInterval) {
        timer?.cancel()
        timer = nil
        guard runsTimer else { return }
        let deadlines = arriving.values.map { $0 + FixedChoices.nearbyMarkAppearDelay }
            + leaving.values.map { $0 + FixedChoices.nearbyMarkLeaveDelay }
        guard let first = deadlines.min() else { return }
        let wait = max(0.05, first - t)
        timer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled else { return }
            self?.settle()
        }
    }

    /// Of `candidates` (a DM's other person, or a group's members), the ones a mark may show for:
    /// near now, and an accepted friend. Never this account, someone blocked, or anyone a request
    /// is still open with, either way.
    ///
    /// - Parameters:
    ///   - candidates: account ids of the conversation's other members.
    ///   - friends: accepted friends (a DM this account started counts only once accepted, so the
    ///     caller leaves out `requested`).
    public nonisolated static func qualifying(
        _ candidates: [String], near: Set<String>, me: String?, friends: Set<String>, blocked: Set<String>, requests: Set<String>
    ) -> Set<String> {
        let me = me?.lowercased()
        let friends = Set(friends.map { $0.lowercased() })
        let blocked = Set(blocked.map { $0.lowercased() })
        let requests = Set(requests.map { $0.lowercased() })
        var result: Set<String> = []
        for candidate in candidates {
            let id = candidate.lowercased()
            guard id != me, near.contains(id), friends.contains(id), !blocked.contains(id), !requests.contains(id) else { continue }
            result.insert(id)
        }
        return result
    }
}
