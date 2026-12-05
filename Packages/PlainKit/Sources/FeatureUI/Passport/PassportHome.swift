import BrowserCore
import DesignSystem
import Foundation
import Messages
import Observation
import PerfSignposts

/// The work with a bound: the mint and the scan check give up instead of waiting forever.
nonisolated func withPassportTimeout<T: Sendable>(
    _ seconds: TimeInterval, _ work: @escaping @MainActor () async throws -> T
) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await work() }
        group.addTask {
            try await Task.sleep(for: .seconds(seconds))
            throw PassportFailure.unreachable
        }
        defer { group.cancelAll() }
        return try await group.next()!
    }
}

/// The signed-in Passport: the code on the card's back, who scanned it, Invite a Friend, the
/// profile, requests, Sign Out and Delete Account
/// (docs/research/messages-share-profile.md §5, docs/research/share-plain.md §2 and §3,
/// docs/research/messages-placement.md §5).
@MainActor
@Observable
public final class PassportHomeModel {
    public enum Leaving: Equatable, Sendable { case signOut, delete }

    /// The code the card's back shows now: the handle, the key fingerprint and a live number.
    public private(set) var code: PassportCode?
    /// "@ana scanned your code.", under the card while it is on screen.
    public private(set) var scan: PassportScan?

    public private(set) var allowance: InviteAllowance?
    public private(set) var isMinting = false
    /// "Creating invite…", once the mint has taken a noticeable time.
    public private(set) var mintIsSlow = false
    public private(set) var inviteFailure: PassportFailure?

    public private(set) var leaving: Leaving?
    public private(set) var leaveFailure: PassportFailure?
    public private(set) var isSavingProfile = false
    public private(set) var profileFailure: PassportFailure?

    /// Opens a conversation by id (Add on the scanner's row, Message on a found card).
    @ObservationIgnored public var onOpenConversation: ((String) -> Void)?

    @ObservationIgnored let service: any PassportService
    @ObservationIgnored let authorizer: any PassportAuthorizing
    @ObservationIgnored let environment: PassportEnvironment
    @ObservationIgnored let isOnline: @Sendable () -> Bool
    @ObservationIgnored private var unshared: Invite?
    @ObservationIgnored private var codeIssued: ContinuousClock.Instant?
    @ObservationIgnored private var codeTimer: Task<Void, Never>?
    @ObservationIgnored private var codeViews = 0
    @ObservationIgnored private var listener: Task<Void, Never>?
    @ObservationIgnored private var mintAttempt = 0

    public init(
        service: any PassportService, authorizer: any PassportAuthorizing, environment: PassportEnvironment = .current(),
        isOnline: (@Sendable () -> Bool)? = nil
    ) {
        self.service = service
        self.authorizer = authorizer
        self.environment = environment
        self.isOnline = isOnline ?? { PassportReachability.shared.isOnline }
    }

    isolated deinit {
        listener?.cancel()
        codeTimer?.cancel()
    }

    public var account: MessagesAccount? { service.account.account }
    public var handle: String? { account?.handle }

    // MARK: The code

    /// Share My Link: the handle and the key fingerprint, never a one-time number.
    public var myLink: URL? {
        handle.map { PassportCode(handle: $0, k: service.codeFingerprint).webURL(environment) }
    }

    /// A code view came on screen (the card's back, My Code): it shows a live code, renewed when
    /// its number dies or is matched, so the code on screen always works.
    public func codeAppeared() {
        codeViews += 1
        listen()
        guard codeViews == 1 else { return }
        Task { await drawCode(force: false) }
    }

    public func codeDisappeared() {
        codeViews = max(0, codeViews - 1)
        guard codeViews == 0 else { return }
        codeTimer?.cancel()
        scan = nil
    }

    private func drawCode(force: Bool) async {
        guard let handle else { return }
        let now = ContinuousClock.now
        let fingerprint = service.codeFingerprint
        // A flip to the front and back keeps the number while it is live.
        let isLive = codeIssued.map { now - $0 < .seconds(FixedChoices.metCodeLife) } ?? false
        if force || !isLive || code?.handle != handle || code?.k != fingerprint {
            // The number travels only beside the fingerprint; without keys the code is the handle.
            let n = fingerprint == nil ? nil : await service.makeCodeNonce()
            guard codeViews > 0, self.handle == handle else { return }
            code = PassportCode(handle: handle, k: fingerprint, n: n)
            codeIssued = ContinuousClock.now
        }
        codeTimer?.cancel()
        guard let issued = codeIssued else { return }
        codeTimer = Task { [weak self] in
            try? await Task.sleep(until: issued + .seconds(FixedChoices.metCodeLife), clock: .continuous)
            guard !Task.isCancelled, let self, self.codeViews > 0 else { return }
            await self.drawCode(force: true)
        }
    }

    private func listen() {
        guard listener == nil else { return }
        let scans = service.scans()
        listener = Task { [weak self] in
            for await scan in scans {
                guard let self else { return }
                // Only while a code view is on screen; otherwise the request is an ordinary one.
                guard self.codeViews > 0 else { continue }
                Signposts.signposter.emitEvent(Signposts.metMatched)
                self.scan = scan
                // Its number is spent: the code on screen is renewed.
                await self.drawCode(force: true)
            }
        }
    }

    /// Add or Message on the scanner's row.
    public func answerScan() async {
        guard let scan else { return }
        self.scan = nil
        if let requestID = scan.requestID {
            let request = service.requests.first { $0.id == requestID }
                ?? FriendRequest(id: requestID, direction: .incoming, from: scan.from, preview: nil, receivedAt: Date())
            do {
                try await service.accept(request)
                onOpenConversation?(requestID)
            } catch {
                self.scan = scan
                Haptic.failed.play()
            }
        } else if let conversation = scan.from.conversationID {
            onOpenConversation?(conversation)
        }
    }

    /// Not Now: the row leaves; the request stays.
    public func dismissScan() { scan = nil }

    // MARK: Invite a Friend

    public func loadAllowance() async {
        allowance = try? await service.inviteAllowance()
    }

    private var hasUnshared: Bool { unshared.map { $0.expiresAt > Date() } ?? false }

    /// The row's value: "1 ready", "2 left", "None left"; nothing when it could not be read.
    public var inviteValue: String? {
        if hasUnshared { return "1 ready" }
        guard let allowance else { return nil }
        if allowance.canMint { return "\(max(1, 3 - allowance.validCount)) left" }
        return allowance.reason == .limit ? "None left" : nil
    }

    public var inviteEnabled: Bool {
        guard !isMinting else { return false }
        if hasUnshared { return allowance?.reason != .hold }
        return allowance?.canMint ?? true
    }

    /// The one sentence under the row: why it is off and when, or what just went wrong.
    public func inviteFooter(now: Date = Date()) -> String? {
        if mintIsSlow { return "Creating invite…" }
        if let line = inviteFailure?.line { return line }
        guard let allowance, !allowance.canMint, !hasUnshared else { return nil }
        switch allowance.reason {
        case .limit?: return allowance.nextAt.map { "You can invite again \(PassportCardText.footerDate($0, now: now))." }
        case .new?: return allowance.nextAt.map { "You can invite friends \(PassportCardText.footerDate($0, now: now).replacingOccurrences(of: "on ", with: "from "))." }
        case .hold?, nil: return "You can't invite friends right now."
        }
    }

    /// Invite a Friend's tap: the link to share. An unshared code is shared again; otherwise one
    /// is minted, bounded to `FixedChoices.inviteMintTimeout`. Nil when it failed (the footer
    /// says why).
    public func invite() async -> (invite: Invite, link: URL)? {
        guard !isMinting else { return nil }
        if hasUnshared, let unshared { return (unshared, InviteCode.link(unshared.code, environment: environment)) }
        isMinting = true
        inviteFailure = nil
        mintAttempt += 1
        let attempt = mintAttempt
        let account = account?.id
        let interval = Signposts.signposter.beginInterval(Signposts.passportInviteMint)
        let slow = Task { [weak self] in
            try? await Task.sleep(for: .seconds(FixedChoices.slowLineDelay))
            guard !Task.isCancelled, let self, self.isMinting, self.mintAttempt == attempt else { return }
            self.mintIsSlow = true
        }
        defer {
            slow.cancel()
            Signposts.signposter.endInterval(Signposts.passportInviteMint, interval)
            isMinting = false
            mintIsSlow = false
        }
        do {
            let service = service
            let minted = try await withPassportTimeout(FixedChoices.inviteMintTimeout) { try await service.mintInvite() }
            // An answer for another account or an older attempt touches nothing.
            guard attempt == mintAttempt, self.account?.id == account else { return nil }
            unshared = minted
            return (minted, InviteCode.link(minted.code, environment: environment))
        } catch {
            guard attempt == mintAttempt else { return nil }
            inviteFailure = PassportFailure(error, isOnline: isOnline())
            Haptic.failed.play()
            await loadAllowance()
            return nil
        }
    }

    /// The share sheet closed. Sent: the code is no longer this phone's to share. Cancelled: it
    /// stays, so cancelling costs nothing.
    public func inviteSheetClosed(_ invite: Invite, completed: Bool) async {
        guard completed, unshared?.id == invite.id else { return }
        unshared = nil
        await loadAllowance()
    }

    // MARK: Profile

    public func saveProfile(name: String, photoJPEG: Data?) async -> Bool {
        guard !isSavingProfile else { return false }
        isSavingProfile = true
        profileFailure = nil
        let interval = Signposts.signposter.beginInterval(Signposts.passportProfileSave)
        defer {
            Signposts.signposter.endInterval(Signposts.passportProfileSave, interval)
            isSavingProfile = false
        }
        let trimmed = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(FixedChoices.profileNameMax))
        do {
            try await service.setProfile(MessagesProfile(name: trimmed, photoJPEG: photoJPEG))
            return true
        } catch {
            profileFailure = PassportFailure(error, isOnline: isOnline())
            Haptic.failed.play()
            return false
        }
    }

    // MARK: Requests

    public var incomingRequests: [FriendRequest] { service.requests.filter { $0.direction == .incoming } }

    /// True when the request was accepted.
    @discardableResult
    public func accept(_ request: FriendRequest) async -> Bool {
        Signposts.signposter.emitEvent(Signposts.passportRequest, "accept")
        do {
            try await service.accept(request)
            return true
        } catch {
            Haptic.failed.play()
            return false
        }
    }

    public func delete(_ request: FriendRequest) async {
        Signposts.signposter.emitEvent(Signposts.passportRequest, "delete")
        do { try await service.delete(request) } catch { Haptic.failed.play() }
    }

    // MARK: Leaving

    /// "Messages on this iPhone are deleted. 2 unsent messages are deleted."
    public func signOutMessage(device: String) -> String {
        let unsent = service.unsentCount
        let base = "Messages on this \(device) are deleted."
        switch unsent {
        case 0: return base
        case 1: return base + " 1 unsent message is deleted."
        default: return base + " \(unsent) unsent messages are deleted."
        }
    }

    public static let deleteMessage = "Your Passport, handle and messages are deleted. Friends keep their copies."

    public func signOut() async {
        guard leaving == nil else { return }
        leaving = .signOut
        leaveFailure = nil
        let interval = Signposts.signposter.beginInterval(Signposts.passportLeave, "signOut")
        await service.signOut()
        Signposts.signposter.endInterval(Signposts.passportLeave, interval)
        forget()
        leaving = nil
    }

    /// Delete Account, behind a fresh sign-in: one system sheet when the last one is not recent
    /// (docs/messages-auth.md §8), so a phone left unlocked can't erase an identity.
    public func deleteAccount() async {
        guard leaving == nil else { return }
        leaving = .delete
        leaveFailure = nil
        let interval = Signposts.signposter.beginInterval(Signposts.passportLeave, "delete")
        do {
            do {
                try await service.deleteAccount()
            } catch MessagesError.reauthRequired {
                try await reauthenticate()
                try await service.deleteAccount()
            }
            forget()
        } catch {
            let failure = PassportFailure(error, isOnline: isOnline())
            if failure != .cancelled {
                leaveFailure = failure
                Haptic.failed.play()
            }
        }
        Signposts.signposter.endInterval(Signposts.passportLeave, interval)
        leaving = nil
    }

    /// The line under Delete Account after a failure.
    public var leaveLine: String? {
        switch leaveFailure {
        case nil: nil
        case .offline?, .unreachable?, .rateLimited?: leaveFailure?.line
        default: "Couldn't delete the account."
        }
    }

    private func reauthenticate() async throws {
        switch service.signInMethod {
        case .apple?:
            let nonce = try await service.appleNonce(.reauth)
            try await service.reauthenticateWithApple(try await authorizer.apple(nonce: nonce))
        case .passkey?:
            let challenge = try await service.passkeySignInBegin(.reauth)
            try await service.passkeySignInFinish(try await authorizer.passkeyAssertion(challenge, onlyLocal: false))
        case .development?, nil:
            throw PassportFailure.signIn
        }
    }

    /// Sign-out drops what this phone held for the account.
    private func forget() {
        unshared = nil
        allowance = nil
        code = nil
        codeIssued = nil
        scan = nil
        codeTimer?.cancel()
    }
}

/// One scanned or linked code: its check and the found card's action
/// (docs/research/messages-share-profile.md §5.2 to §5.3, §6.5).
@MainActor
@Observable
public final class PassportFoundModel: Identifiable {
    public enum Source: Equatable, Sendable {
        /// Plain's own scanner read it: the only source that can show a seal.
        case scan
        /// A link, however it arrived.
        case link
        /// A handle typed in Add a Friend.
        case search
    }

    public enum Phase: Equatable, Sendable {
        case checking
        case found(PassportCheck)
        /// A line, with Try Again where a retry can help.
        case failed(line: String, canRetry: Bool, invites: Bool)
    }

    public let code: PassportCode
    public let source: Source
    public private(set) var phase = Phase.checking
    /// "Checking…", once the wait is noticeable.
    public private(set) var isSlow = false
    public private(set) var isActing = false
    public private(set) var actionFailed = false
    /// The card was closed: an action still on its way opens nothing.
    @ObservationIgnored public private(set) var isDismissed = false

    public func dismissed() { isDismissed = true }

    @ObservationIgnored let service: any PassportService
    @ObservationIgnored let isOnline: @Sendable () -> Bool
    @ObservationIgnored private var attempt = 0
    @ObservationIgnored private var retries = 0

    public init(
        code: PassportCode, source: Source, service: any PassportService,
        isOnline: (@Sendable () -> Bool)? = nil
    ) {
        self.code = code
        self.source = source
        self.service = service
        self.isOnline = isOnline ?? { PassportReachability.shared.isOnline }
    }

    public var handle: String { code.handle }

    private var person: String {
        if case .found(let check) = phase, let name = check.friend.name, !name.isEmpty { return name }
        return "@" + handle
    }

    /// The sheet's title: which action this is.
    public var title: String {
        guard case .found(let check) = phase else { return "Add a Friend" }
        switch check.state {
        case .contact, .devicesChanged: return "@" + handle
        case .identityChanged: return "Identity Changed"
        default: return "Add a Friend"
        }
    }

    public var isVerified: Bool {
        if case .found(let check) = phase { check.verified && check.state != .mismatch } else { false }
    }

    /// The main button's title; nil when there is none.
    public var actionTitle: String? {
        guard case .found(let check) = phase else { return nil }
        switch check.state {
        case .new: return "Add"
        case .contact, .devicesChanged: return "Message"
        case .identityChanged: return "Accept"
        case .blocked: return "Unblock"
        case .mismatch, .notReady: return nil
        }
    }

    /// The line over the button, or in its place.
    public var line: String? {
        switch phase {
        case .checking: return isSlow ? "Checking…" : nil
        case .failed(let line, _, _): return line
        case .found(let check):
            if actionFailed { return "Couldn't add @\(handle)." }
            switch check.state {
            case .new, .contact: return nil
            case .devicesChanged: return "\(person)'s devices changed."
            case .identityChanged: return "\(person)'s identity changed."
            case .mismatch: return "This code doesn't match @\(handle)."
            case .notReady: return "@\(handle) can't get messages yet."
            case .blocked: return "You blocked @\(handle)."
            }
        }
    }

    public var canRetry: Bool {
        if case .failed(_, true, _) = phase { retries < FixedChoices.scanRetryMax } else { false }
    }

    /// A typed handle nobody has: Invite a Friend is the next step (share-plain §2).
    public var offersInvite: Bool {
        if case .failed(_, _, true) = phase { true } else { false }
    }

    /// The check: the lookup, the lists and the trust table, off the main thread, bounded to
    /// `FixedChoices.scanCheckTimeout`. A haptic only when the verdict waited on the network.
    public func check() async {
        attempt += 1
        let mine = attempt
        phase = .checking
        isSlow = false
        actionFailed = false
        let interval = Signposts.signposter.beginInterval(Signposts.scannerCheck)
        let started = ContinuousClock.now
        let slow = Task { [weak self] in
            try? await Task.sleep(for: .seconds(FixedChoices.slowLineDelay))
            guard !Task.isCancelled, let self, self.attempt == mine, self.phase == .checking else { return }
            self.isSlow = true
        }
        let next: Phase
        do {
            let service = service
            let code = code
            let scanned = source == .scan
            next = .found(try await withPassportTimeout(FixedChoices.scanCheckTimeout) { try await service.check(code, scanned: scanned) })
        } catch {
            next = failure(PassportFailure(error, isOnline: isOnline()))
        }
        slow.cancel()
        Signposts.signposter.endInterval(Signposts.scannerCheck, interval)
        // A result for an older attempt is dropped (the fences of §5.2).
        guard mine == attempt else { return }
        isSlow = false
        phase = next
        guard ContinuousClock.now - started > .milliseconds(120) else { return }
        switch next {
        case .found(let check) where check.state == .mismatch || check.state == .notReady: Haptic.failed.play()
        case .found(let check) where check.state == .blocked: break
        case .found: Haptic.success.play()
        case .failed: Haptic.failed.play()
        case .checking: break
        }
    }

    private func failure(_ failure: PassportFailure) -> Phase {
        switch failure {
        case .offline, .unreachable: .failed(line: failure.line ?? "", canRetry: true, invites: false)
        case .rateLimited: .failed(line: "Too many lookups. Try again in a few minutes.", canRetry: false, invites: false)
        case .notFound:
            source == .search
                ? .failed(line: "No one has that handle.", canRetry: false, invites: true)
                : .failed(line: "This code no longer works.", canRetry: false, invites: false)
        default: .failed(line: "Couldn't check @\(handle)'s code.", canRetry: true, invites: false)
        }
    }

    public func retry() async {
        guard canRetry else { return }
        retries += 1
        await check()
    }

    /// Add, Message or Accept: the conversation's id, or nil when it did not happen. Unblock
    /// runs the check again instead.
    public func act(n: String?) async -> String? {
        guard case .found(let check) = phase, !isActing else { return nil }
        isActing = true
        actionFailed = false
        defer { isActing = false }
        let interval = Signposts.signposter.beginInterval(Signposts.scannerAction)
        defer { Signposts.signposter.endInterval(Signposts.scannerAction, interval) }
        do {
            if check.state == .blocked {
                try await service.unblock(accountID: check.friend.id)
                await self.check()
                return nil
            }
            // The number goes back only from a scan (a link never sends one).
            let conversation = try await service.add(check, n: source == .scan ? n : nil)
            return isDismissed ? nil : conversation
        } catch {
            actionFailed = true
            Haptic.failed.play()
            return nil
        }
    }
}
