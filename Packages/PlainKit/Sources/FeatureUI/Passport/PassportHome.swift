import BrowserCore
import DesignSystem
import Foundation
import Messages
import Observation
import PerfSignposts

/// The work with a bound: the scan check gives up instead of waiting forever.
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
    /// What the email-code alert confirms (a fresh sign-in for Delete Account or Set Up Again).
    public enum CodePurpose: Equatable, Sendable { case delete, setUp }

    /// The code the card's back shows now: the handle, the key fingerprint and a live number.
    public private(set) var code: PassportCode?
    /// "@ana scanned your code.", under the card while it is on screen.
    public private(set) var scan: PassportScan?

    public private(set) var leaving: Leaving?
    /// Delete Account for an email account: the code field is up (docs/messages-auth.md §4A).
    public var asksForEmailCode = false
    public private(set) var emailCodePurpose = CodePurpose.delete
    public var emailCodeText = ""
    /// The line over the code field when it asks again: a code that didn't match, or not 6 digits.
    public private(set) var emailCodeHint: String?
    /// Start Fresh is running (review B3).
    public private(set) var isSettingUpAgain = false
    public private(set) var setUpFailure: PassportFailure?
    public private(set) var leaveFailure: PassportFailure?
    /// Which leave `leaveFailure` is about.
    private var failedLeave: Leaving?
    public private(set) var isSavingProfile = false
    public private(set) var profileFailure: PassportFailure?

    /// Opens a conversation by id (Add on the scanner's row, Message on a found card).
    @ObservationIgnored public var onOpenConversation: ((String) -> Void)?
    /// Captures originating browser and side-pane ticket synchronously at the person's tap, BEFORE
    /// `answerScan()` awaits `service.accept` (B3).
    @ObservationIgnored public var prepareOpenConversation: (() -> (@MainActor (String) -> Void))?
    /// Delivers a conversation using a delivery closure captured before async work (B3).
    @ObservationIgnored public var onDeliverPreparedConversation: ((String, @escaping @MainActor (String) -> Void) -> Void)?

    @ObservationIgnored let service: any PassportService
    @ObservationIgnored let authorizer: any PassportAuthorizing
    @ObservationIgnored let environment: PassportEnvironment
    @ObservationIgnored let isOnline: @Sendable () -> Bool
    @ObservationIgnored private var codeIssued: ContinuousClock.Instant?
    @ObservationIgnored private var preparingCode = false

    /// How long the code on hand has left (nil: none issued).
    public var codeLifeLeft: Duration? {
        codeIssued.map { .seconds(FixedChoices.metCodeLife) - (ContinuousClock.now - $0) }
    }

    /// The back's code will be issued anew when the back next comes up (none yet, or its life has
    /// run out): the card's renderer must not show the one it has (`PassportCardTurn`).
    public var codeRenewsOnShow: Bool {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-PlainCodeEachTime") {
            return codeIssued.map { ContinuousClock.now - $0 >= .seconds(2) } ?? true
        }
        #endif
        return codeIssued.map { ContinuousClock.now - $0 >= .seconds(FixedChoices.metCodeLife) } ?? true
    }
    @ObservationIgnored private var codeTimer: Task<Void, Never>?
    @ObservationIgnored private var codeViews = 0
    @ObservationIgnored private var listener: Task<Void, Never>?
    @ObservationIgnored private var emailCodeAnswer: CheckedContinuation<String?, Never>?
    @ObservationIgnored private var isClosed = false
    /// Delete Account while it runs: Cancel and closing the Passport stop it (`cancelDelete`).
    @ObservationIgnored private var deleteWork: Task<Void, any Error>?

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

    /// A finger is down on the card and the code would be issued anew as the back comes up: it is
    /// issued now, so a turn to the back finds it ready (the card's renderer waits for it near
    /// edge-on otherwise). The same moment for its life: the back comes up a tenth of a second on.
    public func prepareCodeForShow() {
        guard codeRenewsOnShow, !preparingCode else { return }
        preparingCode = true
        Task {
            await drawCode(force: false, preparing: true)
            preparingCode = false
        }
    }

    public func codeDisappeared() {
        codeViews = max(0, codeViews - 1)
        guard codeViews == 0 else { return }
        codeTimer?.cancel()
        scan = nil
    }

    private func drawCode(force: Bool, preparing: Bool = false) async {
        guard let handle else { return }
        let now = ContinuousClock.now
        let fingerprint = service.codeFingerprint
        // A flip to the front and back keeps the number while it is live.
        var isLive = codeIssued.map { now - $0 < .seconds(FixedChoices.metCodeLife) } ?? false
        #if DEBUG
        // The card's lane measures the first turn's wait for a code (`PassportFlipTests`): a new
        // code each time the back comes up.
        // (One issued in the last two seconds, at the touch-down of this very turn, is the new one.)
        if ProcessInfo.processInfo.arguments.contains("-PlainCodeEachTime") {
            isLive = codeIssued.map { now - $0 < .seconds(2) } ?? false
        }
        #endif
        if force || !isLive || code?.handle != handle || code?.k != fingerprint {
            // The number travels only beside the fingerprint; without keys the code is the handle.
            let n = fingerprint == nil ? nil : await service.makeCodeNonce()
            guard codeViews > 0 || preparing, self.handle == handle else { return }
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
                // People Nearby's adds are People Nearby's to show.
                guard self.codeViews > 0, scan.via == .code else { continue }
                Signposts.signposter.emitEvent(Signposts.metMatched)
                self.scan = scan
                // Its number is spent: the code on screen is renewed.
                await self.drawCode(force: true)
            }
        }
    }

    /// Add or Message on the scanner's row. Captures the prepared delivery synchronously BEFORE
    /// awaiting `service.accept` (or uses `preparedDelivery` captured at the button tap; B3).
    public func answerScan(preparedDelivery: (@MainActor (String) -> Void)? = nil) async {
        guard let scan else { return }
        let deliver = preparedDelivery ?? prepareOpenConversation?()
        self.scan = nil
        if let requestID = scan.requestID {
            let request = service.requests.first { $0.id == requestID }
                ?? FriendRequest(id: requestID, direction: .incoming, from: scan.from, preview: nil, receivedAt: Date())
            do {
                try await service.accept(request)
                deliverConversation(requestID, deliver: deliver)
            } catch {
                self.scan = scan
                Haptic.failed.play()
            }
        } else if let conversation = scan.from.conversationID {
            deliverConversation(conversation, deliver: deliver)
        }
    }

    private func deliverConversation(_ id: String, deliver: (@MainActor (String) -> Void)?) {
        if let deliver {
            if let onDeliverPreparedConversation {
                onDeliverPreparedConversation(id, deliver)
            } else {
                deliver(id)
            }
            return
        }
        onOpenConversation?(id)
    }

    /// Not Now: the row leaves; the request stays.
    public func dismissScan() { scan = nil }

    // MARK: Invite a Friend

    /// Invite a Friend shares Plain's download link: sign-up is open, so there is no code to
    /// mint or count (decisions, 2026-12-05).
    public var inviteLink: URL { environment.sharePlainURL }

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

    /// Accept or Delete on one request (review M28).
    public enum RequestAction: Equatable, Sendable { case accept, delete }

    /// The requests with an Accept or Delete on its way: that one shows progress, and both of
    /// its buttons wait, so a second tap can't race the first.
    public private(set) var requestWork: [String: RequestAction] = [:]
    /// One line under a request whose Accept or Delete failed.
    public private(set) var requestFailures: [String: String] = [:]

    /// True when the request was accepted.
    @discardableResult
    public func accept(_ request: FriendRequest) async -> Bool {
        await answer(request, .accept)
    }

    @discardableResult
    public func delete(_ request: FriendRequest) async -> Bool {
        await answer(request, .delete)
    }

    private func answer(_ request: FriendRequest, _ action: RequestAction) async -> Bool {
        guard requestWork[request.id] == nil else { return false }
        if action == .accept {
            Signposts.signposter.emitEvent(Signposts.passportRequest, "accept")
        } else {
            Signposts.signposter.emitEvent(Signposts.passportRequest, "delete")
        }
        requestWork[request.id] = action
        requestFailures[request.id] = nil
        defer { requestWork[request.id] = nil }
        do {
            if action == .accept { try await service.accept(request) } else { try await service.delete(request) }
            return true
        } catch {
            requestFailures[request.id] = Self.requestLine(action, PassportFailure(error, isOnline: isOnline()))
            Haptic.failed.play()
            return false
        }
    }

    /// The one line a failed Accept or Delete shows: offline and busy name themselves.
    static func requestLine(_ action: RequestAction, _ failure: PassportFailure) -> String {
        switch failure {
        case .offline, .unreachable, .rateLimited: failure.line ?? ""
        default: action == .accept ? String(localized: "Couldn't accept. Try again.") : String(localized: "Couldn't delete. Try again.")
        }
    }

    // MARK: Leaving

    /// "Messages on this iPhone are deleted. 2 unsent messages are deleted."
    public func signOutMessage(device: String) -> String {
        let unsent = service.unsentCount
        // A key a scan brought goes too (key-recovery-design §0.1, §7.3): one sentence says both.
        switch (service.holdsJoinedKey, unsent > 0) {
        case (false, false): return String(localized: "Messages on this \(device) are deleted.")
        case (false, true): return String(localized: "Messages on this \(device) are deleted. \(unsent) unsent messages are deleted.")
        case (true, false): return String(localized: "Messages and the key on this \(device) are deleted.")
        case (true, true): return String(localized: "Messages and the key on this \(device) are deleted. \(unsent) unsent messages are deleted.")
        }
    }

    public static let deleteMessage = String(localized: "Your Passport, username and messages are deleted. Friends keep their copies.")

    public func signOut() async {
        guard leaving == nil else { return }
        leaving = .signOut
        leaveFailure = nil
        let interval = Signposts.signposter.beginInterval(Signposts.passportLeave, "signOut")
        do {
            try await service.signOut()
            forget()
        } catch {
            // Nothing was erased: the person can try again.
            leaveFailure = PassportFailure(error, isOnline: isOnline())
            failedLeave = .signOut
            Haptic.failed.play()
        }
        Signposts.signposter.endInterval(Signposts.passportLeave, interval)
        leaving = nil
    }

    /// Delete Account, behind a fresh sign-in: one system sheet when the last one is not recent
    /// (docs/messages-auth.md §8), so a phone left unlocked can't erase an identity.
    /// Every step before the deletion itself can be stopped (`cancelDelete`): the Apple sheet, the
    /// code being sent, the code alert, the code being checked. Nothing on screen is ever left
    /// waiting with no way out (owner, 2026-12-09: the code alert could not be answered).
    public func deleteAccount() async {
        // One fresh sign-in at a time: Set Up on This iPhone shares the code alert.
        guard leaving == nil, !isSettingUpAgain else { return }
        leaving = .delete
        leaveFailure = nil
        let interval = Signposts.signposter.beginInterval(Signposts.passportLeave, "delete")
        let work = Task { @MainActor [self] in
            // Stopped before it began (Cancel, or the Passport closed): nothing is asked.
            try Task.checkCancellation()
            guard !isClosed else { throw PassportFailure.cancelled }
            do {
                try await deleteOnServer()
            } catch MessagesError.reauthRequired {
                try await reauthenticate(for: .delete)
                try Task.checkCancellation()
                try await deleteOnServer()
            }
        }
        deleteWork = work
        do {
            try await work.value
            forget()
        } catch {
            let failure = work.isCancelled ? .cancelled : PassportFailure(error, isOnline: isOnline())
            if failure != .cancelled {
                leaveFailure = failure
                failedLeave = .delete
                Haptic.failed.play()
            }
        }
        deleteWork = nil
        emailCodeHint = nil
        Signposts.signposter.endInterval(Signposts.passportLeave, interval)
        leaving = nil
    }

    /// The deletion itself. Once asked it runs to the server's answer even if the person cancels
    /// meanwhile (its own task, which a cancel does not reach), so this phone never keeps an
    /// account the server deleted. The person confirmed it before it was asked.
    private func deleteOnServer() async throws {
        let service = service
        try await Task { @MainActor [self] in
            // Checked where the request starts, with no wait between: a cancel that came while
            // this task was queued still stops it.
            guard !isClosed, deleteWork?.isCancelled != true else { throw PassportFailure.cancelled }
            try await service.deleteAccount()
        }.value
    }

    /// Stops Delete Account at whatever step it waits on, and answers a code alert still up.
    public func cancelDelete() {
        if let deleteWork {
            Signposts.signposter.emitEvent(Signposts.passportCode, "cancel")
            deleteWork.cancel()
        }
        answerEmailCode(nil)
    }

    // MARK: Setting up (review B3, docs/messages-protocol.md §6 "Asking first")

    /// Where setting up this iPhone stands, when it needs a line or a choice; nil once ready.
    public var setupStep: MessagesSetupStep? {
        guard case .settingUp = service.account else { return nil }
        let step = service.setupStep
        return step == .publishing ? nil : step
    }

    /// Where setting up this iPhone stands, publishing included; nil once ready (review N4: Add
    /// a Friend, Scan and Share wait on the whole setup, not only on its choices).
    public var setup: ChatSetup? {
        guard case .settingUp = service.account else { return nil }
        return ChatSetup(service.setupStep)
    }

    /// Start Fresh was tapped (here, on the Messages list, in Site Comments): the confirmation
    /// is up. One flag, so every way in ends at the same question
    /// (docs/research/new-device-keys.md §3.2).
    public var asksStartFresh = false
    /// Start Fresh was tapped outside the Passport and the Passport is opening: the confirmation
    /// goes up once the sheet has settled (a dialog asked for during the sheet's own
    /// presentation is dropped by the system).
    public private(set) var wantsStartFresh = false

    /// Start Fresh from outside the Passport: the Passport opens with the confirmation up.
    public func askStartFresh() {
        Signposts.signposter.emitEvent(Signposts.passportSetUp, "askStartFresh")
        wantsStartFresh = true
    }

    /// Start Fresh tapped on the Passport itself; `othersAsk`: the screen's Sign Out or Delete
    /// Account confirmation is up, so nothing is asked over it.
    public func startFreshTapped(othersAsk: Bool = false) {
        wantsStartFresh = false
        if canAskStartFresh, !othersAsk { asksStartFresh = true }
    }

    /// Nothing else holds the screen: no Start Fresh running, no Sign Out or Delete Account
    /// running, no code alert up. The confirmation and the code alert sit on the same screen and
    /// only one can show (Delete Account's code alert, owner 2026-12-09).
    private var canAskStartFresh: Bool {
        (setupStep == .keyMissing || setupStep == .tooManyDevices) && !isSettingUpAgain && leaving == nil && !asksForEmailCode
    }

    /// The choice is gone (the key came, setup finished, the Passport closed): nothing is asked
    /// later on its behalf.
    public func startFreshSettled() {
        wantsStartFresh = false
        asksStartFresh = false
    }

    /// The Passport's home is on screen and settled: the confirmation that was asked for, if
    /// the choice is still there to make and nothing else is asking (`othersAsk`: the screen's
    /// own Sign Out or Delete Account confirmation is up). Dropped, not deferred: Start Fresh
    /// stays first on the screen.
    public func showStartFreshIfWanted(othersAsk: Bool = false) {
        guard wantsStartFresh else { return }
        wantsStartFresh = false
        if canAskStartFresh, !othersAsk { asksStartFresh = true }
    }

    /// Try Again (too many devices): setup runs once more.
    public func keepWaiting() {
        Signposts.signposter.emitEvent(Signposts.passportSetUp, "keepWaiting")
        setUpFailure = nil
        service.retrySetup()
    }

    /// Start Fresh, confirmed: a new account key, behind a fresh sign-in when the one
    /// that brought the person here is older than 5 minutes.
    public func setUpAgain() async {
        // One fresh sign-in at a time: Delete Account shares the code alert.
        guard !isSettingUpAgain, leaving == nil else { return }
        isSettingUpAgain = true
        setUpFailure = nil
        let interval = Signposts.signposter.beginInterval(Signposts.passportSetUp, "setUpAgain")
        do {
            do {
                try await service.replaceAccountKey()
            } catch MessagesError.reauthRequired {
                // The choice was made for this account: one that changed while the person
                // proved it is never started fresh on its behalf.
                let chosen = service.account.account?.id
                try await reauthenticate(for: .setUp)
                // Closed while the code was checked: the new key waits for the person.
                guard !isClosed else { throw PassportFailure.cancelled }
                guard let chosen, service.account.account?.id == chosen, setupStep == .keyMissing || setupStep == .tooManyDevices
                else { throw MessagesError.notSignedIn }
                try await service.replaceAccountKey()
            }
        } catch {
            let failure = PassportFailure(error, isOnline: isOnline())
            if failure != .cancelled {
                setUpFailure = failure
                Haptic.failed.play()
            }
        }
        Signposts.signposter.endInterval(Signposts.passportSetUp, interval)
        isSettingUpAgain = false
    }

    /// The line under the setup choice after a failure.
    public var setUpLine: String? {
        switch setUpFailure {
        case nil: nil
        case .offline?, .unreachable?, .rateLimited?, .tooManyDevices?: setUpFailure?.line
        default: MessagesWording.startFreshFailed
        }
    }

    /// The line under Delete Account after it or Sign Out failed.
    public var leaveLine: String? {
        switch leaveFailure {
        case nil: nil
        case .offline?, .unreachable?, .rateLimited?: leaveFailure?.line
        case .codeExpired?: String(localized: "That code has expired. Tap Delete Account for a new one.")
        case .codeNotSent?: leaveFailure?.line
        default: failedLeave == .signOut ? String(localized: "Couldn't sign out.") : String(localized: "Couldn't delete the account.")
        }
    }

    private func reauthenticate(for purpose: CodePurpose) async throws {
        switch service.signInMethod {
        case .apple?, .passkey?:
            // No screen signs in with a passkey (decisions, 2026-12-05): an account from an older
            // build that signed in with one reauthenticates with Apple, which works when it has
            // Apple linked; otherwise the server refuses and the line says so.
            let nonce = try await service.appleNonce(.reauth)
            try Task.checkCancellation()
            let credential = try await authorizer.apple(nonce: nonce)
            try Task.checkCancellation()
            try await service.reauthenticateWithApple(credential)
        case .email?:
            try Task.checkCancellation()
            try await service.emailReauthStart()
            // The Passport closed while the code went out: no alert to answer.
            try Task.checkCancellation()
            guard !isClosed else { throw PassportFailure.cancelled }
            emailCodePurpose = purpose
            emailCodeHint = nil
            defer { emailCodeHint = nil }
            // Asked until a code works, the person cancels, or the server stops taking tries
            // (`email_code_expired` after 5 wrong codes, a limit): those end with the line.
            while true {
                // Asking again: after the last alert has gone, or the new one is not shown.
                if emailCodeHint != nil { try await Task.sleep(for: FixedChoices.passportCodeAskAgainAfter) }
                // The Passport closed or the step was cancelled meanwhile: never an alert for no one.
                guard !isClosed, !Task.isCancelled else { throw PassportFailure.cancelled }
                emailCodeText = ""
                asksForEmailCode = true
                let code = await withCheckedContinuation { emailCodeAnswer = $0 }
                guard let code, !code.isEmpty, !Task.isCancelled, !isClosed else { throw PassportFailure.cancelled }
                guard code.count == Self.emailCodeDigits else {
                    emailCodeHint = Self.codeHintLength
                    continue
                }
                do {
                    try await service.emailReauthFinish(code: code)
                    return
                } catch {
                    try Task.checkCancellation()
                    guard PassportFailure(error, isOnline: isOnline()) == .codeWrong else { throw error }
                    emailCodeHint = Self.codeHintWrong
                }
            }
        case .development?, nil:
            throw PassportFailure.signIn
        }
    }

    /// The Passport is closing: a code alert still waiting is answered with Cancel.
    public func closing() {
        isClosed = true
        startFreshSettled()
        cancelDelete()
    }

    /// The Passport is on screen (again).
    public func opened() { isClosed = false }

    /// The code alert's answer: the code, or nil for Cancel.
    public func answerEmailCode(_ code: String?) {
        asksForEmailCode = false
        let answer = emailCodeAnswer
        emailCodeAnswer = nil
        if answer != nil {
            if code == nil { Signposts.signposter.emitEvent(Signposts.passportCode, "cancel") } else { Signposts.signposter.emitEvent(Signposts.passportCode, "code") }
        }
        // Digits only (a pasted "123 456" works); a code of another length is asked again.
        answer?.resume(returning: code.map { String($0.filter(\.isASCII).filter(\.isNumber)) })
    }

    /// The server's codes, emailed and App Review's fixed ones alike, are 6 digits.
    static let emailCodeDigits = 6
    static let codeHintWrong = String(localized: "That code didn't match. Try again.")
    static let codeHintLength = String(localized: "Enter the 6-digit code.")

    /// Sign-out drops what this phone held for the account.
    private func forget() {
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
        /// A commenter tapped in Site Comments (docs/decisions.md, "Site Comments: a tap on a
        /// person"): the card opens from what this phone already knows, with no request; only
        /// the card's button reaches the server, as the same action by username would.
        case comment
    }

    public enum Phase: Equatable, Sendable {
        case checking
        case found(PassportCheck)
        /// A line, with Try Again where a retry can help.
        case failed(line: String, canRetry: Bool, invites: Bool)
    }

    public let code: PassportCode
    public let source: Source
    /// The commenter as the thread named them (account and username); nil for every other source.
    public let commenter: Friend?
    public private(set) var phase = Phase.checking
    /// "Checking…", once the wait is noticeable.
    public private(set) var isSlow = false
    public private(set) var isActing = false
    public private(set) var actionFailed = false
    /// What a commenter's action met, said in its own words (a limit, offline), in place of
    /// "Couldn't add @ana.".
    public private(set) var actionLine: String?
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
        commenter = nil
    }

    /// A commenter's card: `person` is the comment's author id and username, nothing more. The
    /// card shows at once from the lists this phone keeps (friends, requests, blocks); no lookup
    /// runs until its button is tapped.
    public init(commenter person: Friend, service: any PassportService, isOnline: (@Sendable () -> Bool)? = nil) {
        code = PassportCode(handle: person.handle)
        source = .comment
        commenter = Friend(id: person.id, handle: person.handle)
        self.service = service
        self.isOnline = isOnline ?? { PassportReachability.shared.isOnline }
        phase = .found(Self.known(commenter!, service: service))
    }

    /// Where the user stands with `person`, from this phone's own lists: blocked, a friend (with
    /// their conversation and the name they gave), or neither. Requests are read live by
    /// `isRequested` and `theirRequest`. A stranger's name is never known here: a request
    /// shows a name only once it is accepted, so the card shows the username alone.
    static func known(_ person: Friend, service: any PassportService) -> PassportCheck {
        let id = person.id.lowercased()
        let friend = service.friends.first { $0.id.lowercased() == id }
        let blocked = friend?.isBlocked == true || service.blockedAccountIDs.contains { $0.lowercased() == id }
        var shown = Friend(id: person.id, handle: person.handle)
        if let friend, !blocked {
            shown.name = friend.name
            shown.conversationID = friend.conversationID
        }
        shown.isBlocked = blocked
        return PassportCheck(friend: shown, verified: false, state: blocked ? .blocked : friend != nil ? .contact : .new)
    }

    /// The check the card stands on: for a commenter, worked out again from the lists each time
    /// it is read, so a block, an accept or an unblock elsewhere shows at once.
    private var current: PassportCheck? {
        guard case .found(let check) = phase else { return nil }
        guard let commenter else { return check }
        return Self.known(commenter, service: service)
    }

    public var handle: String { code.handle }

    private var person: String {
        if let name = current?.friend.name, !name.isEmpty { return name }
        return "@" + handle
    }

    /// The card's one action (docs/research/add-friends-redesign.md §3.4).
    public enum Action: Equatable, Sendable {
        /// Sends the request; the card then says Requested with Message.
        case add
        case message
        /// Accepts the request this person sent.
        case accept
        /// A scan matched a friend's new key: accepts it, verified.
        case acceptKey
        case unblock
        /// A code that doesn't match: back to the camera.
        case scanAgain
        case tryAgain
    }

    /// Sent from this card: the conversation the request made.
    public private(set) var requestedConversation: String?
    /// Their request, accepted from this card: its conversation.
    public private(set) var acceptedConversation: String?
    public var acceptedHere: Bool { acceptedConversation != nil }
    /// A scanned Accept went through, and its verification did not: Scan Again verifies.
    public private(set) var verifyFailed = false

    /// The person's name when the check found one, else their username.
    public var shownName: String { person }

    /// The line under the name: their username, and where things stand.
    public var subtitle: String? {
        let name = current?.friend.name
        let state: String? = acceptedHere ? AddFriendsWording.friends : isRequested ? AddFriendsWording.requested : nil
        return AddFriendsWording.line(name, handle: handle, state: state)
    }

    /// The account asked this person and they have not answered.
    private var isRequested: Bool {
        // Accepted while the card is open: friends now, no longer "Requested".
        if commenter != nil, current?.state == .contact { return false }
        return requestedConversation != nil || ourRequest != nil
    }

    /// This account's request to them, waiting for their answer.
    private var ourRequest: FriendRequest? {
        guard let check = current else { return nil }
        return service.requests.first { $0.direction == .outgoing && !$0.isGroup && $0.from.id.lowercased() == check.friend.id.lowercased() }
    }

    /// Their request to this account, when they sent one.
    private var theirRequest: FriendRequest? {
        guard let check = current else { return nil }
        return service.requests.first { $0.direction == .incoming && !$0.isGroup && $0.from.id.lowercased() == check.friend.id.lowercased() }
    }

    public var isVerified: Bool {
        if case .found(let check) = phase { check.verified && check.state != .mismatch } else { false }
    }

    public var action: Action? {
        guard let check = current else { return nil }
        // Blocked wins over a request either way: the request stays unanswered until Unblock.
        if commenter != nil, check.state == .blocked { return .unblock }
        if acceptedHere || isRequested { return .message }
        switch check.state {
        case .new: return theirRequest != nil ? .accept : .add
        case .contact, .devicesChanged: return theirRequest != nil ? .accept : .message
        // A link never changes trust: Message opens the conversation, whose notice has the choice.
        case .identityChanged: return source == .scan ? .acceptKey : check.friend.conversationID != nil ? .message : nil
        case .blocked: return .unblock
        case .mismatch: return source == .scan ? .scanAgain : nil
        case .notReady: return .tryAgain
        }
    }

    /// The main button's title; nil when there is none.
    public var actionTitle: String? {
        switch action {
        case .add?: AddFriendsWording.add
        case .message?: AddFriendsWording.message
        case .accept?, .acceptKey?: AddFriendsWording.accept
        case .unblock?: AddFriendsWording.unblock
        case .scanAgain?: String(localized: "Scan Again")
        case .tryAgain?: AddFriendsWording.tryAgain
        case nil: nil
        }
    }

    /// The line over the button, or in its place.
    public var line: String? {
        switch phase {
        case .checking: return isSlow ? AddFriendsWording.checking : nil
        case .failed(let line, _, _): return line
        case .found:
            guard let check = current else { return nil }
            if let actionLine { return actionLine }
            if actionFailed { return AddFriendsWording.couldntAdd(handle) }
            if verifyFailed { return AddFriendsWording.couldntVerify(handle) }
            switch check.state {
            case .new, .contact, .devicesChanged: return nil
            // A changed key is the conversation's to show; a scan that matched the new one says so.
            case .identityChanged: return source == .scan || check.friend.conversationID == nil ? String(localized: "\(person)'s identity changed.") : nil
            case .mismatch: return String(localized: "This code doesn't match @\(handle).")
            case .notReady: return AddFriendsWording.notReady(handle)
            case .blocked: return AddFriendsWording.blocked(handle)
            }
        }
    }

    public var canRetry: Bool {
        if case .failed(_, true, _) = phase { retries < FixedChoices.scanRetryMax } else { false }
    }

    /// A link nobody has any more: Share My Link is the next step.
    public var offersInvite: Bool {
        if case .failed(_, _, true) = phase { true } else { false }
    }

    /// The check: the lookup, the lists and the trust table, off the main thread, bounded to
    /// `FixedChoices.scanCheckTimeout`. A haptic only when the verdict waited on the network.
    public func check() async {
        // A commenter's card stands on this phone's lists: nothing is looked up to show it.
        if let commenter {
            attempt += 1
            actionFailed = false
            actionLine = nil
            phase = .found(Self.known(commenter, service: service))
            return
        }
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
        case .rateLimited(let seconds): .failed(line: MessagesLimit.lookups.message(retryAfter: seconds), canRetry: false, invites: false)
        case .notFound:
            source == .search
                ? .failed(line: AddFriendsWording.noAccount(handle), canRetry: false, invites: true)
                : .failed(line: String(localized: "This code no longer works."), canRetry: false, invites: false)
        default: .failed(line: String(localized: "Couldn't check @\(handle)'s code."), canRetry: true, invites: false)
        }
    }

    public func retry() async {
        guard canRetry else { return }
        retries += 1
        await check()
    }

    /// The card's action: the conversation to open, or nil to stay (Add and Accept answer on
    /// the card: "Requested" or "Friends", then Message). Unblock runs the check again; Scan Again
    /// and Try Again are the view's.
    public func act(n: String?) async -> String? {
        guard let check = current, !isActing, let action else { return nil }
        isActing = true
        actionFailed = false
        actionLine = nil
        defer { isActing = false }
        if commenter != nil { return await actOnCommenter(check, action: action) }
        let interval = Signposts.signposter.beginInterval(Signposts.scannerAction)
        defer { Signposts.signposter.endInterval(Signposts.scannerAction, interval) }
        let started = ContinuousClock.now
        do {
            switch action {
            case .unblock:
                try await service.unblock(accountID: check.friend.id)
                await self.check()
                return nil
            case .accept:
                guard let request = theirRequest else { return nil }
                try await service.accept(request)
                acceptedConversation = request.id
                // A scan that matched still verifies them, with its number for their phone; when
                // that fails the card says so (they are friends either way).
                if source == .scan, check.verified {
                    do { _ = try await service.add(check, n: n) } catch { verifyFailed = true }
                }
                if ContinuousClock.now - started > .milliseconds(120) { Haptic.success.play() }
                announceToVoiceOver(AddFriendsWording.friends)
                return nil
            case .message:
                if let requestedConversation { return isDismissed ? nil : requestedConversation }
                if let acceptedConversation { return isDismissed ? nil : acceptedConversation }
                // Never `add` for a changed identity: that would accept the new key unseen.
                if check.state == .identityChanged { return isDismissed ? nil : check.friend.conversationID }
                let conversation = try await service.add(check, n: nil)
                return isDismissed ? nil : conversation
            case .add:
                // The number goes back only from a scan (a link never sends one).
                let conversation = try await service.add(check, n: source == .scan ? n : nil)
                requestedConversation = conversation
                if ContinuousClock.now - started > .milliseconds(120) { Haptic.success.play() }
                announceToVoiceOver(AddFriendsWording.requested)
                return nil
            case .acceptKey:
                let conversation = try await service.add(check, n: nil)
                return isDismissed ? nil : conversation
            case .scanAgain, .tryAgain:
                return nil
            }
        } catch {
            actionFailed = true
            Haptic.failed.play()
            return nil
        }
    }

    // MARK: A commenter's card

    /// The card's button for a commenter. Every step is the one Add Friends takes for a typed
    /// username: a lookup by username right before Add (it counts against the server's 60 an
    /// hour), the account it finds must be the commenter's, and the request is the ordinary one
    /// (the server's new-people limit: 20 a day in an account's first week, 50 after; one message
    /// until they answer). Nothing about the
    /// comment or the site goes with it.
    private func actOnCommenter(_ check: PassportCheck, action: Action) async -> String? {
        let interval = Signposts.signposter.beginInterval(Signposts.commentsPersonAction, "\(Self.signpostName(action), privacy: .public)")
        defer { Signposts.signposter.endInterval(Signposts.commentsPersonAction, interval) }
        let started = ContinuousClock.now
        var step = MessagesLimit.lookups
        do {
            switch action {
            case .unblock:
                try await service.unblock(accountID: check.friend.id)
                return nil
            case .accept:
                guard let request = theirRequest else { return nil }
                try await service.accept(request)
                acceptedConversation = request.id
                if ContinuousClock.now - started > .milliseconds(120) { Haptic.success.play() }
                announceToVoiceOver(AddFriendsWording.friends)
                return nil
            case .message:
                if let conversation = requestedConversation ?? acceptedConversation ?? ourRequest?.id ?? check.friend.conversationID {
                    return isDismissed ? nil : conversation
                }
                // A friend whose conversation is not on this phone yet: the engine opens it.
                let fresh = try await freshCheck(of: check.friend)
                step = .requests
                let conversation = try await service.add(fresh, n: nil)
                return isDismissed ? nil : conversation
            case .add:
                let fresh = try await freshCheck(of: check.friend)
                step = .requests
                let conversation = try await service.add(fresh, n: nil)
                requestedConversation = conversation
                if ContinuousClock.now - started > .milliseconds(120) { Haptic.success.play() }
                announceToVoiceOver(AddFriendsWording.requested)
                return nil
            case .acceptKey, .scanAgain, .tryAgain:
                return nil
            }
        } catch {
            let failure = error as? PassportFailure ?? PassportFailure(error, isOnline: isOnline())
            switch failure {
            case .notFound:
                // The account is gone (deleted or ended since the thread loaded): a calm line,
                // no button.
                phase = .failed(line: AddFriendsWording.noAccount(handle), canRetry: false, invites: false)
            case .rateLimited(let seconds): actionLine = step.message(retryAfter: seconds)
            case .offline: actionLine = MessagesWording.offline
            case .unreachable: actionLine = MessagesWording.unreachable
            default: actionFailed = true
            }
            Haptic.failed.play()
            return nil
        }
    }

    /// A line the card's host says on it (a block that did not go through).
    func say(_ line: String) {
        actionLine = line
        Haptic.failed.play()
    }

    /// The lookup Add needs (the engine acts only on a current check). It must find the
    /// commenter's own account: a username that changed hands since the thread loaded is
    /// refused, never added. A block or an account not ready shows on the card instead.
    private func freshCheck(of person: Friend) async throws -> PassportCheck {
        let service = service
        let code = PassportCode(handle: person.handle)
        let fresh = try await withPassportTimeout(FixedChoices.scanCheckTimeout) { try await service.check(code, scanned: false) }
        guard fresh.friend.id.lowercased() == person.id.lowercased() else { throw PassportFailure.notFound }
        switch fresh.state {
        case .new, .contact, .devicesChanged: return fresh
        case .notReady:
            actionLine = AddFriendsWording.notReady(person.handle)
            throw PassportFailure.cancelled
        default: throw PassportFailure.notAllowed
        }
    }

    private static func signpostName(_ action: Action) -> String {
        switch action {
        case .add: "add"
        case .message: "message"
        case .accept: "accept"
        case .unblock: "unblock"
        case .acceptKey, .scanAgain, .tryAgain: "other"
        }
    }
}
