import Foundation

/// Prekey rules for the sender and the owning device (protocol §7).
public enum PrekeyRules {
    public enum Refusal: Error, Equatable, Sendable {
        /// The prekey names a list version above the accepted one: fetch the list first (rule 3).
        case needNewerList
        /// No offered prekey is valid for this device now. The device is treated as dormant.
        case noCurrentPrekey
    }

    /// The prekey a sender seals to: the one whose window contains `nowMs` (the server's time when
    /// the engine knows it, else the sender's own clock), signed by the device key from the
    /// accepted list, naming this account and device (rule 3). With none, and `aheadAllowanceMs`
    /// above zero (no server time), the earliest window starting at most that far ahead: a clock
    /// a few minutes slow still reaches a device that just enrolled. Never an expired window,
    /// never one further ahead.
    public static func select(
        from offered: [SignedPrekey], device: DeviceList.Entry, account: ID16, acceptedListVersion: UInt64, nowMs: UInt64,
        aheadAllowanceMs: UInt64 = 0
    ) -> Result<SignedPrekey, Refusal> {
        var needNewer = false
        var ahead: SignedPrekey?
        for p in offered {
            let current = p.prekey.contains(nowMs)
            let soon = !current && aheadAllowanceMs > 0 && p.prekey.notBefore > nowMs
                && p.prekey.notBefore - nowMs <= aheadAllowanceMs
            guard current || soon else { continue }
            guard p.prekey.accountID == account, p.prekey.deviceID == device.deviceID, p.isSigned(by: device.deviceKey)
            else { continue }
            if p.prekey.listVersion > acceptedListVersion {
                needNewer = true
                continue
            }
            if current { return .success(p) }
            if ahead.map({ p.prekey.notBefore < $0.prekey.notBefore }) ?? true { ahead = p }
        }
        if let ahead { return .success(ahead) }
        return .failure(needNewer ? .needNewerList : .noCurrentPrekey)
    }

    /// The `not_before` of each window to sign so that 5 lie ahead (rule 1): the current window and
    /// the four after it, each starting where the previous one ends. With no usable window (a new
    /// device, or one that was away past its last window) the first starts now.
    public static func windowsToCreate(existing: [Prekey], nowMs: UInt64) -> [UInt64] {
        let live = existing.filter { $0.notAfter > nowMs }.sorted { $0.notBefore < $1.notBefore }
        var count = live.count
        var start = live.last?.notAfter ?? nowMs
        var out = [UInt64]()
        while count < MessagesRules.prekeyWindowsAhead {
            out.append(start)
            start += MessagesRules.prekeyWindowMs
            count += 1
        }
        return out
    }

    /// The private prekeys to delete (rule 6): each retired prekey whose watermark this device has
    /// committed or recorded, and, whatever the server says, each one 30 days and 1 hour past its
    /// `not_after`. The NSE never calls this (rule 7).
    public static func deletable(
        held: [(id: ID16, notAfter: UInt64)], retired: [(id: ID16, watermark: UInt64)], queueCommitted: UInt64, nowMs: UInt64
    ) -> [ID16] {
        let drained = Set(retired.filter { $0.watermark <= queueCommitted }.map(\.id))
        return held.filter { p in
            drained.contains(p.id) || (nowMs >= p.notAfter && nowMs - p.notAfter >= MessagesRules.prekeyHardDeleteMs)
        }.map(\.id)
    }
}

/// One device a bundle is sealed to.
public struct SealTarget: Equatable, Sendable {
    public let account: ID16
    public let device: ID16
    public let prekey: SignedPrekey
}

public struct Audience: Equatable, Sendable {
    public let targets: [SealTarget]
    /// Accounts the bundle names as excluded, shown "Not delivered to Ana" (§6 rule 2).
    public let excluded: [ID16]
    /// Other members none of whose devices had a usable prekey now (a window not yet started on
    /// the sender's clock, none fetched yet): the send waits and tries again with fresh bundles,
    /// so nothing meant for them is lost (lead ruling, 2026-12-16).
    public let waiting: [ID16]

    public init(targets: [SealTarget], excluded: [ID16], waiting: [ID16] = []) {
        self.targets = targets
        self.excluded = excluded
        self.waiting = waiting
    }
}

public enum AudienceFailure: Error, Equatable, Sendable {
    /// No pin for a member yet: fetch its list (first contact), then plan again.
    case needList(ID16)
    /// A prekey names a newer list than the accepted one: fetch it, then plan again.
    case needNewerList(ID16)
}

/// The required devices of a `message` bundle (protocol §8): every non-dormant device in the
/// accepted list of every member, the sender's own devices included, minus the accounts the bundle
/// excludes. Accounts in `changed` are excluded; deleted accounts are never sealed to.
public enum AudiencePlanner {
    public struct Offered: Sendable {
        public let dormant: Bool
        public let prekeys: [SignedPrekey]

        public init(dormant: Bool, prekeys: [SignedPrekey]) {
            self.dormant = dormant
            self.prekeys = prekeys
        }
    }

    public static func plan(
        members: [ID16], ownAccount: ID16, trust: (ID16) -> ContactTrust?, offered: (ID16, ID16) -> Offered?, nowMs: UInt64,
        aheadAllowanceMs: UInt64 = 0
    ) -> Result<Audience, AudienceFailure> {
        var targets = [SealTarget](), excluded = [ID16](), waiting = [ID16]()
        for account in members.sorted() {
            guard let t = trust(account) else { return .failure(.needList(account)) }
            if t.deleted { continue }
            guard let devices = t.sendDevices else {
                // The own account cannot be excluded; a `changed` own pin stops the send instead.
                if account == ownAccount { return .failure(.needList(account)) }
                excluded.append(account)
                continue
            }
            var reached = false, unready = false
            for d in devices {
                // No offer for a listed device (the server has no prekey of it) or a dormant one:
                // skipped, as rule 5 says; only a window the clock has not reached is waited for.
                guard let o = offered(account, d.deviceID), !o.dormant else { continue }
                switch PrekeyRules.select(
                    from: o.prekeys, device: d, account: account, acceptedListVersion: t.head.list.version, nowMs: nowMs,
                    aheadAllowanceMs: aheadAllowanceMs
                ) {
                case .success(let p):
                    targets.append(SealTarget(account: account, device: d.deviceID, prekey: p))
                    reached = true
                case .failure(.needNewerList): return .failure(.needNewerList(account))
                case .failure(.noCurrentPrekey): unready = true
                }
            }
            if account != ownAccount, unready, !reached { waiting.append(account) }
        }
        return .success(Audience(targets: targets, excluded: excluded, waiting: waiting))
    }
}

/// Resend requests and answers (protocol §11 "Resend requests").
public enum ResendRules {
    public enum RequestDecision: Equatable, Sendable {
        case send
        case wait(untilMs: UInt64)
        /// Stop: "This message couldn't be opened."
        case giveUp
    }

    /// Rule 1: at most once per id per 24 h, 3 times in all, and none after 7 days.
    public static func request(attempts: Int, lastAttemptMs: UInt64?, firstFailureMs: UInt64, nowMs: UInt64) -> RequestDecision {
        if nowMs >= firstFailureMs, nowMs - firstFailureMs >= MessagesRules.resendRequestWindowMs { return .giveUp }
        if attempts >= MessagesRules.resendRequestsPerMessage { return .giveUp }
        if let last = lastAttemptMs, nowMs < last + MessagesRules.resendRequestSpacingMs {
            return .wait(untilMs: last + MessagesRules.resendRequestSpacingMs)
        }
        return .send
    }

    /// Rule 2: a sending device answers only a device it sealed the bundle to, whose account is
    /// not `changed`, that is in its account's current accepted list, for a message sent in the
    /// last 7 days that is not unsent or deleted, fewer than 3 times.
    public static func mayAnswer(
        requesterDevice: ID16, requester: ContactTrust, audience: Set<ID16>, sentAtMs: UInt64, nowMs: UInt64,
        unsentOrDeleted: Bool, answersSoFar: Int
    ) -> Bool {
        guard audience.contains(requesterDevice), requester.state != .changed, !requester.deleted,
              requester.head.list.device(requesterDevice) != nil, !unsentOrDeleted,
              answersSoFar < MessagesRules.resendAnswersPerDevice
        else { return false }
        return nowMs < sentAtMs || nowMs - sentAtMs <= MessagesRules.sentAudienceTTLMs
    }
}
