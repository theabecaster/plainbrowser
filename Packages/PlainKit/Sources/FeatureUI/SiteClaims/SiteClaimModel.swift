#if os(iOS)
import BrowserCore
import DesignSystem
import Foundation
import Messages
import Observation
import PerfSignposts

/// What the claim screen says about a site's claim, in one line (docs/research/
/// site-claim-design.md §4.3, §4.4). One rule, read by the screen, the Passport's Sites and the
/// tests.
nonisolated enum SiteClaimStatus: Equatable, Sendable {
    case waiting, stillWaiting, yours
    case wrongValue, alias, unreadable
    /// Someone else holds the site; their record's value, to delete.
    case taken(value: String?)
    case missing(until: Date?)
    /// Nobody added the record in time.
    case expired
    case ended

    init(_ claim: SiteClaim, now: Date) {
        switch claim.state {
        case .active: self = .yours
        case .waiting: self = .taken(value: claim.otherValue)
        case .paused: self = .missing(until: claim.pausedUntil)
        case .ended: self = claim.endReason == "expired" ? .expired : .ended
        case .pending:
            switch claim.problem {
            case .wrongValue: self = .wrongValue
            case .alias: self = .alias
            case .unreadable: self = .unreadable
            case .noneYet, nil:
                let began = claim.expiresAt?.addingTimeInterval(-FixedChoices.siteClaimLife)
                self = (began.map { now.timeIntervalSince($0) } ?? 0) >= FixedChoices.siteClaimStillWaiting ? .stillWaiting : .waiting
            }
        }
    }

    /// Plain looks for the record while the screen is open.
    var isLooking: Bool {
        switch self {
        case .yours, .expired, .ended: false
        default: true
        }
    }
}

/// One site's claim screen: the record to add, and whether Plain has found it. It makes the claim
/// when it opens (the record needs its value), and looks for the record by itself while it is on
/// screen (`watch`). The claim itself is `SiteClaims`'.
@MainActor @Observable final class SiteClaimModel {
    let host: String
    let claims: SiteClaims
    /// Opened from the site's comments: a claim that ended begins anew. From the Passport's Sites
    /// it shows as it is, with Start Again.
    private let startsNew: Bool
    private var didStart = false

    /// Why there is no claim to show.
    private(set) var refusal: SiteClaimError?
    /// The last look did not reach the server.
    private(set) var isOffline = false
    private(set) var isStarting = false
    /// Stop Managing did not go through.
    var stopFailed = false
    /// The time the lines are worked out for: moved on by each look.
    private(set) var now: Date

    /// Copy or Send to Someone was used: coming back to Plain looks at once.
    @ObservationIgnored var didHandOver = false
    @ObservationIgnored private let clock: @Sendable () -> Date
    @ObservationIgnored private let sleep: @Sendable (Duration) async throws -> Void
    /// Looks made while the screen has been open: the gap grows after the first ones.
    @ObservationIgnored private var looks = 0

    @ObservationIgnored private let row: UUID?

    init(
        host: String, claims: SiteClaims, startsNew: Bool, row: UUID? = nil, clock: @escaping @Sendable () -> Date = { Date() },
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.host = host
        self.claims = claims
        self.startsNew = startsNew
        self.row = row
        self.clock = clock
        self.sleep = sleep
        now = clock()
    }

    var claim: SiteClaim? {
        // A row of Sites opens its own claim, also an ended one beside a newer; Start Again
        // leaves it for the new one.
        if let row, !didStart { return claims.list.first { $0.id == row } }
        let claim = claims.claim(for: host)
        return startsNew && !didStart && claim?.state == .ended ? nil : claim
    }

    var status: SiteClaimStatus? { claim.map { SiteClaimStatus($0, now: now) } }

    /// The screen is up: the claim it has, or a new one.
    func open() async {
        claims.onScreen = host
        await claims.prepare()
        if claim == nil { await start() }
    }

    func closed() {
        if claims.onScreen == host { claims.onScreen = nil }
    }

    /// A new claim: the screen's first, or Start Again.
    func start() async {
        guard !isStarting else { return }
        isStarting = true
        refusal = nil
        let signposter = Signposts.signposter
        let interval = signposter.beginInterval(Signposts.claimOpen, id: signposter.makeSignpostID())
        do throws(SiteClaimError) {
            _ = try await claims.start(host: host)
            didStart = true
        } catch {
            refusal = error
        }
        signposter.endInterval(Signposts.claimOpen, interval)
        now = clock()
        looks = 0
        isStarting = false
    }

    /// Looks for the record until it is found or the caller stops (the screen closed, or Plain
    /// went to the back). A new claim waits first: a look before the record can exist makes DNS
    /// services remember that there is none (`FixedChoices.siteClaimFirstLook`).
    func watch() async {
        guard status?.isLooking == true else { return }
        var wait = didHandOver || looks > 0 ? .zero : firstWait
        didHandOver = false
        while !Task.isCancelled, status?.isLooking == true {
            if wait > .zero { do { try await sleep(wait) } catch { return } }
            guard !Task.isCancelled, status?.isLooking == true else { return }
            await look()
            wait = looks < FixedChoices.siteClaimQuickLooks ? FixedChoices.siteClaimLookGap : FixedChoices.siteClaimSlowLookGap
        }
    }

    private var firstWait: Duration {
        guard let claim, claim.state == .pending, let end = claim.expiresAt else { return .zero }
        let age = clock().timeIntervalSince(end.addingTimeInterval(-FixedChoices.siteClaimLife))
        return max(.zero, FixedChoices.siteClaimFirstLook - .seconds(max(0, age)))
    }

    private func look() async {
        guard let claim else { return }
        looks += 1
        let was = claim.state
        let signposter = Signposts.signposter
        let interval = signposter.beginInterval(Signposts.claimCheck, id: signposter.makeSignpostID())
        do throws(SiteClaimError) {
            let found = try await claims.look(claim)
            isOffline = false
            if found.state == .active, was != .active { Haptic.success.play() }
        } catch {
            isOffline = error == .offline
        }
        signposter.endInterval(Signposts.claimCheck, interval)
        now = clock()
    }

    /// Stop Managing, or a claim put away before it was proved. True: it is gone.
    func stop() async -> Bool {
        guard let claim else { return false }
        let signposter = Signposts.signposter
        let interval = signposter.beginInterval(Signposts.claimStop, id: signposter.makeSignpostID())
        defer { signposter.endInterval(Signposts.claimStop, interval) }
        do throws(SiteClaimError) {
            try await claims.release(claim)
            Haptic.close.play()
            return true
        } catch {
            stopFailed = true
            return false
        }
    }
}

/// Every sentence of the claim screen and the Passport's Sites (docs/research/
/// site-claim-design.md §4.6; the words approved by the owner, 2026-12-22).
nonisolated enum SiteClaimWording {
    static let title = String(localized: "Your Site")
    static let sites = String(localized: "Sites")
    static func instruction(host: String) -> String { String(localized: "Add this record where you manage \(host)'s domain.") }
    static let type = String(localized: "Type")
    static let name = String(localized: "Name")
    static let value = String(localized: "Value")
    static let copy = String(localized: "Copy")
    static let copyFullName = String(localized: "Copy Full Name")
    static let send = String(localized: "Send to Someone")
    static let stop = String(localized: "Stop Managing")
    static func stopQuestion(host: String) -> String { String(localized: "Stop Managing \(host)") }
    /// A claim nobody proved yet is not managed: it is put away.
    static let remove = String(localized: "Remove Site")
    static func removeQuestion(host: String) -> String { String(localized: "Remove \(host)") }
    static let startAgain = String(localized: "Start Again")
    static let empty = String(localized: "No sites yet.")

    static func day(_ date: Date) -> String { date.formatted(.dateTime.month(.abbreviated).day()) }

    static func line(_ status: SiteClaimStatus, host: String) -> String {
        switch status {
        case .waiting: String(localized: "Waiting for the record.")
        case .stillWaiting: String(localized: "Still waiting.")
        case .yours: String(localized: "\(host) is yours to manage.")
        case .wrongValue: String(localized: "The record's value doesn't match. Copy it again.")
        case .alias: String(localized: "_plain points somewhere else. Remove that, then add the TXT record.")
        case .unreadable: String(localized: "Plain can't read \(host)'s records right now.")
        case .taken: String(localized: "Someone else manages this site. Delete their record and keep yours. \(host) is yours a day later.")
        case .missing(let until?): String(localized: "Plain can't find the record. Put it back by \(day(until)) to keep \(host).")
        case .missing(nil): String(localized: "Plain can't find the record.")
        case .expired: String(localized: "Plain stopped looking.")
        case .ended: String(localized: "You no longer manage \(host).")
        }
    }

    /// The state alone, for a row of Sites, which already says the site's name.
    static func rowLine(_ status: SiteClaimStatus, host: String) -> String {
        switch status {
        case .yours: String(localized: "Yours to manage.")
        case .unreadable: String(localized: "Plain can't read its records right now.")
        case .taken: String(localized: "Someone else manages this site.")
        case .missing(let until?): String(localized: "Plain can't find the record. Put it back by \(day(until)).")
        case .ended: String(localized: "No longer managed.")
        case .waiting, .stillWaiting, .wrongValue, .alias, .missing(nil), .expired: line(status, host: host)
        }
    }

    static func line(_ refusal: SiteClaimError) -> String {
        switch refusal {
        case .offline: String(localized: "You're offline.")
        case .notClaimable: String(localized: "This site can't be claimed.")
        case .daily: String(localized: "You can add another site tomorrow.")
        case .open: String(localized: "Finish or remove a site first.")
        case .full: String(localized: "Plain can't take new sites right now.")
        case .server, .notSignedIn, .gone: String(localized: "Couldn't load.")
        }
    }

    /// What Send to Someone shares. It names no account.
    static func message(
        host: String, record: SiteClaim.Record, by end: Date?, language: String? = FixedChoices.appLanguage
    ) -> String {
        var lines = [
            String(localized: "Please add this DNS record for \(host)."),
            String(localized: "Type: \(record.type)"),
            String(localized: "Name: \(record.name) (full name: \(record.fullName))"),
            String(localized: "Value: \(record.value)"),
        ]
        lines.append(end.map { String(localized: "Add it by \(day($0)). It lets me manage \(host)'s comments in the Plain browser.") }
            ?? String(localized: "It lets me manage \(host)'s comments in the Plain browser."))
        lines.append(FixedChoices.sitePageURL(language: language).absoluteString)
        return lines.joined(separator: "\n")
    }
}
#endif
