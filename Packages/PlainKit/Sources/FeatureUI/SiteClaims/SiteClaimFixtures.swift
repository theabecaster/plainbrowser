#if os(iOS) && DEBUG
import BrowserCore
import Foundation
import Messages

/// Site claims on fake data, for UI tests and captures (Debug builds only): the claim screen's
/// states, the owner's thread and the Passport's Sites. Nothing reaches a network.
@MainActor enum SiteClaimFixtures {
    /// A claim in one of its states, for `host`.
    enum State: String, CaseIterable, Sendable {
        case pending, still, wrong, alias, unreadable, taken, missing, active, expired, ended
    }

    nonisolated static func claim(_ state: State, host: String, mode: SiteClaim.Mode = .open, now: Date = Date()) -> SiteClaim {
        var claim = SiteClaim(
            id: UUID(), host: host, state: .pending,
            record: .init(type: "TXT", name: "_plain", fullName: "_plain.\(host)", value: "plain-site=7KQ4M2XWJ9TR5VBN3HCP8DFGZA"),
            problem: .noneYet, expiresAt: now.addingTimeInterval(FixedChoices.siteClaimLife), mode: mode
        )
        switch state {
        case .pending: break
        case .still: claim.expiresAt = now.addingTimeInterval(FixedChoices.siteClaimLife - 2 * 3600)
        case .wrong: claim.problem = .wrongValue
        case .alias: claim.problem = .alias
        case .unreadable: claim.problem = .unreadable
        case .taken: (claim.state, claim.problem, claim.otherValue) = (.waiting, nil, "plain-site=W3XHT8PC6YNB2RKD5MQJ9FVG4A")
        case .missing: (claim.state, claim.problem, claim.expiresAt, claim.pausedUntil) = (.paused, nil, nil, now.addingTimeInterval(5 * 86400))
        case .active: (claim.state, claim.problem, claim.expiresAt, claim.canManage) = (.active, nil, nil, true)
        case .expired: (claim.state, claim.problem, claim.record, claim.endReason) = (.ended, nil, nil, "expired")
        case .ended: (claim.state, claim.problem, claim.record, claim.endReason) = (.ended, nil, nil, "record_gone")
        }
        claim.canTurnOn = claim.canManage && mode == .off
        return claim
    }

    /// - Parameter found: the first look finds the record this long after it is asked.
    static func claims(_ list: [SiteClaim], refuses: SiteClaimError? = nil, found: Bool = false) -> SiteClaims {
        SiteClaims(account: Account(), calls: Calls(list: list, refuses: refuses, found: found))
    }

    /// The account the claims belong to. `SiteClaims` keeps it.
    private final class Account: SiteClaimsAccount {
        let sessionAccountID: String? = SiteCommentsFixtures.account(1)
    }

    private actor Calls: SiteClaimsCalls {
        private var claims: [SiteClaim]
        private let refuses: SiteClaimError?
        private let found: Bool

        init(list: [SiteClaim], refuses: SiteClaimError?, found: Bool) {
            (claims, self.refuses, self.found) = (list, refuses, found)
        }

        func list() -> [SiteClaim] { claims }

        func start(host: String) async throws(SiteClaimError) -> SiteClaim {
            try? await Task.sleep(for: .milliseconds(200))
            if let refuses { throw refuses }
            claims.removeAll { $0.host == host }
            claims.append(SiteClaimFixtures.claim(.pending, host: host))
            return claims[claims.count - 1]
        }

        func look(_ id: UUID) async throws(SiteClaimError) -> SiteClaim {
            guard let index = claims.firstIndex(where: { $0.id == id }) else { throw .gone }
            if found {
                var active = SiteClaimFixtures.claim(.active, host: claims[index].host)
                (active.id, active.record) = (id, claims[index].record)
                claims[index] = active
            }
            return claims[index]
        }

        func release(_ id: UUID) { claims.removeAll { $0.id == id } }

        func setMode(_ mode: SiteClaim.Mode, claim id: UUID) async throws(SiteClaimError) -> SiteClaim {
            guard let index = claims.firstIndex(where: { $0.id == id }) else { throw .gone }
            claims[index].mode = mode
            claims[index].canTurnOn = mode == .off
            return claims[index]
        }
    }
}
#endif
