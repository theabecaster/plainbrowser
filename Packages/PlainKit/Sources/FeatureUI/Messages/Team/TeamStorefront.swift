import BrowserCore
import Foundation
import StoreKit
import Synchronization

/// The App Store storefront this phone buys from (the EU gate, docs/research/team-friend-design.md
/// §10.7). It follows the App Store account, not where the phone is, and needs no permission. The
/// chat sends it with the `team_assist` read, each question and each consent word; the server and
/// Plain Team give no cloud answers to a listed storefront or to none.
nonisolated enum TeamStorefront {
    /// The storefront's code (ISO 3166-1 alpha-3, like `FRA`), or nil when StoreKit has none within
    /// `FixedChoices.teamStorefrontReadTimeout`. Off the main thread; never waits longer.
    @concurrent static func current() async -> String? {
        let once = Once()
        return await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
            once.set(continuation)
            Task.detached(priority: .utility) { once.resume(await Storefront.current?.countryCode) }
            Task.detached(priority: .utility) {
                try? await Task.sleep(for: .seconds(FixedChoices.teamStorefrontReadTimeout))
                once.resume(nil)
            }
        }
    }

    /// Resumes its continuation once: the first of the answer and the time limit wins.
    nonisolated private final class Once: Sendable {
        private let state = Mutex<(continuation: CheckedContinuation<String?, Never>?, value: String??)>((nil, nil))

        func set(_ continuation: CheckedContinuation<String?, Never>) {
            let early: String?? = state.withLock { s in
                if let value = s.value { return value }
                s.continuation = continuation
                return nil
            }
            if let early { continuation.resume(returning: early) }
        }

        func resume(_ value: String?) {
            let waiting: CheckedContinuation<String?, Never>? = state.withLock { s in
                guard s.value == nil else { return nil }
                s.value = .some(value)
                defer { s.continuation = nil }
                return s.continuation
            }
            waiting?.resume(returning: value)
        }
    }
}
