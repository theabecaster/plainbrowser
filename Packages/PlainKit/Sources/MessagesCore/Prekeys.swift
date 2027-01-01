import Foundation

public enum PrekeyRules {
    public enum Refusal: Error, Equatable, Sendable {
        /// The prekey names a list version above the accepted one: fetch the list first (rule 3).
        case needNewerList
        /// No offered prekey is valid for this device now. The device is treated as dormant.
        case noCurrentPrekey
    }

    /// The prekey a sender seals to (rule 3): the one whose window contains `nowMs`, signed by the
    /// device key from the accepted list. With no server time, `aheadAllowanceMs` lets a slow clock
    /// take the earliest window that far ahead. Never an expired window.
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

    /// The `not_before` of each window to sign so that `windows` are ready (rule 1). With no usable
    /// window the first starts now.
    public static func windowsToCreate(existing: [Prekey], nowMs: UInt64, windows: Int = Keeping.standard.prekeyWindows) -> [UInt64] {
        windowsToCreate(liveUntil: existing.map(\.notAfter), nowMs: nowMs, windows: windows)
    }

    /// The same, from the ends of the windows held.
    public static func windowsToCreate(liveUntil ends: [UInt64], nowMs: UInt64, windows: Int) -> [UInt64] {
        let live = ends.filter { $0 > nowMs }
        var count = live.count
        var start = live.max() ?? nowMs
        var out = [UInt64]()
        while count < windows {
            out.append(start)
            start += MessagesRules.prekeyWindowMs
            count += 1
        }
        return out
    }

    /// Rule 6: each retired prekey whose watermark this device has recorded and, whatever the
    /// server says, each one a row's life and 1 hour past its `not_after`. `readToEndMs`: the
    /// server's time when this device last asked for the end of its queue and took all of it. What
    /// was sealed to a window that ended an hour before is then in the store, so a key whose
    /// watermark never comes goes too. The NSE never calls this (rule 7).
    public static func deletable(
        held: [(id: ID16, notAfter: UInt64)], retired: [(id: ID16, watermark: UInt64)], queueCommitted: UInt64, nowMs: UInt64,
        keeping: Keeping = .standard, readToEndMs: UInt64? = nil
    ) -> [ID16] {
        let drained = Set(retired.filter { $0.watermark <= queueCommitted }.map(\.id))
        return held.filter { p in
            drained.contains(p.id) || (nowMs >= p.notAfter && nowMs - p.notAfter >= keeping.prekeyHardDeleteMs)
                || readToEndMs.map { $0 >= p.notAfter && $0 - p.notAfter >= MessagesRules.hourMs } ?? false
        }.map(\.id)
    }
}

public struct SealTarget: Equatable, Sendable {
    public let account: ID16
    public let device: ID16
    public let prekey: SignedPrekey
}

public struct Audience: Equatable, Sendable {
    public let targets: [SealTarget]
    /// Accounts the bundle names as excluded, shown "Not delivered to Ana" (§6 rule 2).
    public let excluded: [ID16]
    /// Members none of whose devices had a usable prekey now: the send waits for fresh bundles, so
    /// nothing meant for them is lost.
    public let waiting: [ID16]
    /// Members with listed devices, all of them dormant or unknown to the server. A group goes on
    /// without them (§7 rule 5); a chat of two has nobody else, so its messages wait (§7 rule 3).
    public let away: [ID16]

    public init(targets: [SealTarget], excluded: [ID16], waiting: [ID16] = [], away: [ID16] = []) {
        self.targets = targets
        self.excluded = excluded
        self.waiting = waiting
        self.away = away
    }
}

public enum AudienceFailure: Error, Equatable, Sendable {
    /// Fetch the member's list (first contact), then plan again.
    case needList(ID16)
    /// Fetch the newer list, then plan again.
    case needNewerList(ID16)
}

/// The required devices of a `message` bundle (protocol §8). Accounts in `changed` are excluded;
/// deleted accounts are never sealed to.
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
        var targets = [SealTarget](), excluded = [ID16](), waiting = [ID16](), away = [ID16]()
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
                // Dormant, or no prekey at the server: skipped, as rule 5 says. Only a window the
                // clock has not reached is waited for.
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
            if account != ownAccount, !reached {
                if unready { waiting.append(account) } else { away.append(account) }
            }
        }
        return .success(Audience(targets: targets, excluded: excluded, waiting: waiting, away: away))
    }
}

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

    /// Rule 2: which resend requests a sending device answers.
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
