import BrowserCore
import Foundation
import Messages
import Testing
@testable import FeatureUI

/// A scripted system sheet.
@MainActor
final class ScriptedAuthorizer: PassportAuthorizing {
    var appleCancels = false
    var name: (String?, String?) = ("Abraham", "Gonzalez")
    private(set) var log: [String] = []

    func apple(nonce: String) async throws -> AppleCredential {
        log.append("apple")
        if appleCancels { throw PassportFailure.cancelled }
        return AppleCredential(identityToken: "token", authorizationCode: "code", nonce: nonce, givenName: name.0, familyName: name.1)
    }

}

extension UserDefaults {
    /// A defaults suite of its own, empty: the Passport's kept names never cross tests.
    static func passportTest() -> UserDefaults {
        let name = "PassportTests.\(UUID().uuidString)"
        let made = UserDefaults(suiteName: name)!
        made.removePersistentDomain(forName: name)
        return made
    }
}

@MainActor
final class RecordedMusic: PassportMusic {
    private(set) var cues: [String] = []
    func offer() { cues.append("offer") }
    func handle() { cues.append("handle") }
    func print() { cues.append("print") }
    func stamp() { cues.append("stamp") }
    func resolve() { cues.append("resolve") }
    func fade() { cues.append("fade") }
}

@MainActor
@Suite struct PassportFlowTests {
    let service = PassportFixtureService()
    let authorizer = ScriptedAuthorizer()
    let music = RecordedMusic()

    private func flow() -> PassportFlow {
        PassportFlow(service: service, authorizer: authorizer, environment: .dev, music: music, isOnline: { true }, defaults: .passportTest())
    }

    private func settle(_ condition: @MainActor () -> Bool) async {
        for _ in 0..<400 where !condition() { try? await Task.sleep(for: .milliseconds(5)) }
    }

    /// The music glyph shows only on a sign-up with music (an intro's Messages step); the sheet
    /// from the browser has none (owner, 2026-12-05: music only in the intros).
    @Test func theGlyphFollowsTheMusic() {
        #expect(flow().hasMusic)
        let quiet = PassportFlow(service: service, authorizer: authorizer, environment: .dev, isOnline: { true }, defaults: .passportTest())
        #expect(!quiet.hasMusic)
    }

    @Test func newAccountWithApple_handleThenPrint() async {
        let flow = flow()
        #expect(flow.stage == .offer)
        #expect(flow.offerLine == "Message friends and comment on any site.")
        await flow.continueWithApple()
        // Sign-up is open: one Apple sheet, then the handle.
        #expect(flow.stage == .handle)
        #expect(flow.failure == nil)
        // The Apple name seeds the handle and is never sent.
        #expect(flow.handleText == "abraham")
        await settle { flow.handleStatus == .available }
        #expect(flow.handleStatus == .available)
        var signedUp = false
        flow.onSignedUp = { signedUp = true }
        await flow.setHandle()
        #expect(flow.stage == .print)
        flow.stamped()
        flow.finishPrint()
        #expect(flow.stage == .home)
        #expect(signedUp)
        #expect(music.cues == ["offer", "handle", "print", "stamp", "resolve"])
        #expect(authorizer.log == ["apple"])
        #expect(service.calls.filter { $0.hasPrefix("signInWithApple") } == ["signInWithApple"])
    }

    @Test func appleNamePrefillsTheProfile() async {
        let flow = flow()
        await flow.continueWithApple()
        #expect(flow.nameText == "Abraham Gonzalez")
        #expect(flow.handleText == "abraham")
        // Hide My Email with no name: both empty, and the name fills the username until it is typed in.
        let bare = PassportFixtureService()
        authorizer.name = (nil, nil)
        let other = PassportFlow(service: bare, authorizer: authorizer, environment: .dev, isOnline: { true }, defaults: .passportTest())
        await other.continueWithApple()
        #expect(other.stage == .handle)
        #expect(other.nameText.isEmpty && other.handleText.isEmpty)
        other.setNameText("Kai Lee")
        #expect(other.handleText == "kai")
        other.setHandleText("kaiboat")
        other.setNameText("Mia")
        #expect(other.handleText == "kaiboat")
    }

    /// The one page's parts follow the flow, and an address being sent to stays as it was sent.
    @Test func formPhasesAndTheAddressWhileSending() async {
        let flow = flow()
        #expect(flow.formPhase == .start)
        flow.startEmail()
        #expect(flow.formPhase == .email)
        #expect(flow.formPhase.isEngaged)
        flow.setEmailText("ana@example.com")
        service.script.delay = .milliseconds(200)
        async let send: Void = flow.sendCode()
        await settle { flow.busy == .email }
        flow.setEmailText("ben@example.com")
        #expect(flow.emailText == "ana@example.com")
        await send
        #expect(flow.formPhase == .code)
        #expect(flow.sentTo == "ana@example.com")
        service.script.delay = .zero
        flow.setCodeText("123456")
        await settle { flow.stage == .handle }
        #expect(flow.formPhase == .profile)
    }

    @Test func emailSignUp_codeThenProfile() async {
        let flow = flow()
        flow.startEmail()
        #expect(flow.stage == .email)
        #expect(flow.emailStep == .address)
        flow.setEmailText("ana@example")
        #expect(!flow.canSendCode)
        flow.setEmailText(" Ana@Example.com ")
        #expect(flow.emailText == "Ana@Example.com")
        await flow.sendCode()
        #expect(flow.emailStep == .code)
        #expect(flow.sentTo == "ana@example.com")
        #expect(!flow.canResend())
        #expect(flow.canResend(now: Date().addingTimeInterval(31)))
        // A wrong code: the line says so and the digits stay to fix.
        flow.setCodeText("12-34-50")
        #expect(flow.codeText == "123450")
        await settle { flow.busy == nil && flow.failure != nil }
        #expect(flow.failure == .codeWrong)
        #expect(flow.codeText == "123450")
        // The sixth digit sends it.
        flow.setCodeText("123456")
        await settle { flow.stage == .handle }
        #expect(flow.stage == .handle)
        // Nothing from the address fills the username.
        #expect(flow.handleText.isEmpty)
        #expect(service.calls.contains("emailSignInStart:ana@example.com"))
        #expect(service.calls.contains("emailSignInFinish:123456"))
    }

    @Test func aClosedPassportReopensOnTheCodeStep() async {
        let flow = flow()
        flow.startEmail()
        flow.setEmailText("ana@example.com")
        await flow.sendCode()
        let draft = flow.emailDraft
        #expect(draft?.email == "ana@example.com")
        let next = PassportFlow(service: service, authorizer: authorizer, environment: .dev, isOnline: { true }, defaults: .passportTest())
        next.restore(try! #require(draft))
        #expect(next.stage == .email && next.emailStep == .code && next.sentTo == "ana@example.com")
        #expect(!next.canResend())
        // A code past its 10 minutes is not restored.
        let late = PassportFlow(service: service, authorizer: authorizer, environment: .dev, isOnline: { true }, defaults: .passportTest())
        late.restore(try! #require(draft), now: Date().addingTimeInterval(601))
        #expect(late.stage == .offer)
    }

    @Test func emailReturningUserGoesStraightIn() async {
        service.script.existingHandle = "abe"
        let flow = flow()
        var signedIn = false
        flow.onSignedIn = { signedIn = true }
        flow.startEmail()
        flow.setEmailText("abe@example.com")
        await flow.sendCode()
        flow.setCodeText("123456")
        await settle { flow.stage == .home }
        #expect(signedIn)
        // Signed out later, the offer comes back, not the code.
        try? await service.signOut()
        await settle { flow.stage == .offer }
        #expect(flow.stage == .offer)
    }

    @Test func emailFailuresSayWhatToDo() async {
        let flow = flow()
        flow.startEmail()
        flow.setEmailText("ana@example.com")
        service.script.nextFailure = .server(code: "email_send_failed")
        await flow.sendCode()
        #expect(flow.emailStep == .address)
        #expect(flow.failure?.line == "We couldn't send your code. Try again in a moment.")
        await flow.sendCode()
        service.script.nextFailure = .server(code: "email_code_expired")
        flow.setCodeText("123456")
        await settle { flow.failure != nil }
        #expect(flow.failure?.line == "That code has expired. Tap Resend Code for a new one.")
        flow.changeEmail()
        #expect(flow.emailStep == .address)
        #expect(flow.emailText == "ana@example.com")
        flow.closeEmail()
        #expect(flow.stage == .offer)
    }

    @Test func existingAccountGoesStraightIn() async {
        service.script.existingHandle = "abe"
        let flow = flow()
        var signedIn = false
        flow.onSignedIn = { signedIn = true }
        await flow.continueWithApple()
        #expect(flow.stage == .home)
        #expect(signedIn)
        #expect(music.cues == ["offer", "fade"])
    }

    @Test func cancelledSheetShowsNothing() async {
        authorizer.appleCancels = true
        let flow = flow()
        await flow.continueWithApple()
        #expect(flow.stage == .offer)
        #expect(flow.failure == nil)
        #expect(flow.busy == nil)
    }

    @Test func failuresNameTheirCause() async {
        let offline = PassportFlow(service: service, authorizer: authorizer, environment: .dev, isOnline: { false }, defaults: .passportTest())
        service.script.nextFailure = .offline
        await offline.continueWithApple()
        #expect(offline.failure == .offline)
        #expect(offline.failure?.line == "You're offline. Check your connection, then try again.")
        let online = flow()
        service.script.nextFailure = .offline
        await online.continueWithApple()
        #expect(online.failure?.line == "Messages can't be reached right now.")
        service.script.nextFailure = .server(code: "apple_token")
        await online.continueWithApple()
        #expect(online.failure?.line == "Couldn't sign in. Try again.")
        service.script.nextFailure = .rateLimited(retryAfter: 30)
        await online.continueWithApple()
        #expect(online.failure?.line == "Too many tries. Try again in a minute.")
        // The server's account cap: no code to ask for, one plain line.
        service.script.signUpsClosed = true
        await online.continueWithApple()
        #expect(online.stage == .offer)
        #expect(online.failure == .signUpsClosed)
        #expect(online.failure?.line == "New accounts are paused for now.")
        // The server's daily account limit (review N19): honest, with when to come back.
        service.script.signUpsClosed = false
        service.script.nextFailure = .server(code: "signups_paused")
        await online.continueWithApple()
        #expect(online.stage == .offer)
        #expect(online.failure == .signUpsPausedToday)
        #expect(online.failure?.line == "New accounts are paused for now. Try again tomorrow.")
    }

    @Test func handleFieldStates() async {
        authorizer.name = (nil, nil)
        let flow = flow()
        await flow.continueWithApple()
        #expect(flow.stage == .handle)
        #expect(flow.handleStatus == .empty)
        flow.setHandleText("ab")
        #expect(flow.handleStatus == .problem(.tooShort))
        #expect(flow.handleStatus.line == "Use at least 3 characters.")
        #expect(!flow.handleStatus.isUnavailable)
        flow.setHandleText("ab-c")
        #expect(flow.handleStatus.line == "Use letters, numbers, periods or underscores.")
        flow.setHandleText("ana")
        #expect(flow.handleStatus == .checking)
        await settle { flow.handleStatus != .checking }
        #expect(flow.handleStatus == .problem(.unavailable))
        #expect(flow.handleStatus.line == "That username isn't available. Try another.")
        #expect(!flow.canSetHandle)
        // Only the answer for what is in the field counts.
        flow.setHandleText("anab")
        flow.setHandleText("anabel")
        await settle { flow.handleStatus == .available }
        #expect(service.calls.filter { $0.hasPrefix("checkHandle") } == ["checkHandle:ana", "checkHandle:anabel"])
        // Twenty at most.
        flow.setHandleText(String(repeating: "x", count: 30))
        #expect(flow.handleText.count == 20)
    }

    /// Return on the username (docs/ui-reference.md, "The Return key"): while the name is being
    /// checked it continues once the check says it is free; on a taken or short name it does
    /// nothing (the line says why); after a failed check it checks again, then continues.
    @Test func returnOnTheUsernameContinuesWhenItCan() async {
        let flow = flow()
        await flow.continueWithApple()
        flow.setHandleText("ab")
        await flow.submitHandle()
        #expect(flow.stage == .handle)
        #expect(!flow.continuesWhenChecked)
        flow.setHandleText("ana")
        await settle { flow.handleStatus != .checking }
        await flow.submitHandle()
        #expect(flow.stage == .handle, "a taken name never continues")
        // Pressed during the check: it continues by itself once the name is free.
        flow.setHandleText("anabel")
        #expect(flow.handleStatus == .checking)
        await flow.submitHandle()
        #expect(flow.continuesWhenChecked)
        await settle { flow.stage == .print }
        #expect(flow.stage == .print)
    }

    /// A change to the username after Return drops the pending Continue: only what was there when
    /// Return was pressed may continue.
    @Test func returnDuringTheCheckIsDroppedByAnEdit() async {
        let flow = flow()
        await flow.continueWithApple()
        flow.setHandleText("anabel")
        await flow.submitHandle()
        flow.setHandleText("anabelle")
        #expect(!flow.continuesWhenChecked)
        await settle { flow.handleStatus == .available }
        try? await Task.sleep(for: .milliseconds(50))
        #expect(flow.stage == .handle)
    }

    @Test func aHandleLostToARaceTurnsTheFieldRed() async {
        let flow = flow()
        await flow.continueWithApple()
        flow.setHandleText("zoe")
        await settle { flow.handleStatus == .available }
        service.script.takenHandles.insert("zoe")
        await flow.setHandle()
        #expect(flow.stage == .handle)
        #expect(flow.handleStatus == .problem(.unavailable))
    }

    @Test func closingFadesTheMusic() async {
        let flow = flow()
        flow.closing()
        #expect(music.cues == ["offer", "fade"])
    }
}

@MainActor
@Suite struct PassportHomeTests {
    let service = PassportFixtureService.signedIn()
    let authorizer = ScriptedAuthorizer()

    private func home() -> PassportHomeModel {
        PassportHomeModel(service: service, authorizer: authorizer, environment: .dev, isOnline: { true })
    }

    private func settle(_ condition: @MainActor () -> Bool) async {
        // Up to 10 s: the test Macs run many lanes at once.
        for _ in 0..<2000 where !condition() { try? await Task.sleep(for: .milliseconds(5)) }
    }

    @Test func linkCarriesTheFingerprintAndNoNumber() {
        #expect(home().myLink?.absoluteString == "https://dev.plainbrowser.com/@abe#k=\(PassportFixtureService.fingerprint)")
    }

    @Test func codeOnScreenIsLive_andAScanRenewsIt() async throws {
        let home = home()
        home.codeAppeared()
        await settle { home.code != nil }
        let first = try #require(home.code)
        #expect(first.handle == "abe")
        #expect(first.k == PassportFixtureService.fingerprint)
        #expect(first.n != nil)
        #expect(PassportCode.parse(first.webString(.dev), environment: .dev) == first)
        // A flip to the front and back keeps it.
        home.codeDisappeared()
        home.codeAppeared()
        try await Task.sleep(for: .milliseconds(30))
        #expect(home.code == first)
        service.simulateScan(by: "leo")
        await settle { home.scan != nil }
        #expect(home.scan?.from.handle == "leo")
        await settle { home.code != first }
        #expect(home.code?.n != first.n)
        // Add accepts the request and opens it.
        var opened: String?
        home.onOpenConversation = { opened = $0 }
        await home.answerScan()
        #expect(opened == "request-leo")
        #expect(home.scan == nil)
    }

    /// A finger on the card issues a code to be renewed (`prepareCodeForShow`), once: touches that
    /// become a scroll or are cancelled issue nothing more while it lives, and the back that then
    /// comes up shows that same code, its life counted from the touch.
    @Test func aTouchIssuesTheCodeOnceAndTheBackShowsIt() async throws {
        let home = home()
        #expect(home.codeRenewsOnShow)
        home.prepareCodeForShow()
        await settle { home.code != nil }
        let first = try #require(home.code)
        #expect(!home.codeRenewsOnShow)
        let left = try #require(home.codeLifeLeft)
        #expect(left > .seconds(FixedChoices.metCodeLife - 5) && left <= .seconds(FixedChoices.metCodeLife))
        // More touches (scrolls, cancelled): no new code. The guard is synchronous: nothing is
        // started for a live code.
        for _ in 0..<5 { home.prepareCodeForShow() }
        for _ in 0..<20 { await Task.yield() }
        #expect(home.code == first)
        // The back comes up: the same code (its issue is still live).
        home.codeAppeared()
        for _ in 0..<20 { await Task.yield() }
        #expect(home.code == first)
    }

    @Test func noScanRowWithoutACodeOnScreen() async throws {
        let home = home()
        home.codeAppeared()
        await settle { home.code != nil }
        home.codeDisappeared()
        service.simulateScan()
        try await Task.sleep(for: .milliseconds(40))
        #expect(home.scan == nil)
    }

    @Test func inviteAFriendSharesTheDownloadLink() {
        #expect(home().inviteLink == PassportEnvironment.dev.sharePlainURL)
    }

    @Test func signOutNamesTheLoss() async {
        let home = home()
        #expect(home.signOutMessage(device: "iPhone") == "Messages on this iPhone are deleted.")
        service.unsentCount = 2
        #expect(home.signOutMessage(device: "iPad") == "Messages on this iPad are deleted. 2 unsent messages are deleted.")
        service.unsentCount = 1
        // One plural key: without the catalog (package tests) it reads "1 unsent messages".
        let device = "iPhone", one = 1
        #expect(home.signOutMessage(device: device) == String(localized: "Messages on this \(device) are deleted. \(one) unsent messages are deleted."))
        await home.signOut()
        #expect(service.account == .signedOut)
    }

    /// Sign Out that could not keep what it must (auth §7.8: the Keychain refused an ended
    /// token) erased nothing: the account stays and the line says so.
    @Test func aSignOutThatFailsSaysSo() async {
        let home = home()
        service.script.failOn["signOut"] = .server(code: "keychain")
        await home.signOut()
        #expect(service.account.isReady)
        #expect(home.leaveLine == "Couldn't sign out.")
        #expect(home.leaving == nil)
        await home.signOut()
        #expect(service.account == .signedOut)
    }

    @Test func deleteAccountAsksForAFreshSignInOnce() async {
        let home = home()
        await home.deleteAccount()
        #expect(service.account == .signedOut)
        #expect(authorizer.log == ["apple"])
        #expect(service.calls.suffix(4) == ["deleteAccount", "appleNonce:reauth", "reauthApple", "deleteAccount"])
    }

    /// N16: a limited Delete says the server's real wait, never "a few minutes".
    @Test func deleteAccountLimitedSaysTheRealWait() async {
        let home = home()
        service.script.nextFailure = .rateLimited(retryAfter: 39_300)
        await home.deleteAccount()
        #expect(service.account.isReady)
        #expect(home.leaveLine == "Too many tries. Try again in 11 hours.")
        service.script.nextFailure = .rateLimited(retryAfter: 400)
        await home.deleteAccount()
        #expect(home.leaveLine == "Too many tries. Try again in 7 minutes.")
    }

    @Test func deleteAccountCancelledChangesNothing() async {
        authorizer.appleCancels = true
        let home = home()
        await home.deleteAccount()
        #expect(service.account.isReady)
        #expect(home.leaveLine == nil)
        #expect(home.leaving == nil)
    }

    @Test func profileNameIsTrimmed() async {
        let home = home()
        #expect(await home.saveProfile(name: "  Abe G  ", photoJPEG: nil))
        #expect(service.profile.name == "Abe G")
        #expect(await home.saveProfile(name: String(repeating: "x", count: 80), photoJPEG: nil))
        #expect(service.profile.name.count == 40)
    }

    @Test func requests() async {
        let home = home()
        let before = home.incomingRequests.count
        let request = home.incomingRequests[0]
        #expect(await home.accept(request))
        // The sample has a DM request and a group invite (safety, 2026-12-06): only the accepted one goes.
        #expect(!home.incomingRequests.contains { $0.id == request.id })
        #expect(home.incomingRequests.count == before - 1)
    }

    // MARK: Delete Account's fresh sign-in (owner, 2026-12-09: the code alert could not be answered)

    /// An email account, as App Review's is: signed in by a code.
    private func emailHome(code: String = "123456") -> PassportHomeModel {
        if let account = service.account.account { service.show(.ready(account), method: .email) }
        service.script.emailCode = code
        return home()
    }

    private func deleteCalls() -> Int { service.calls.filter { $0 == "deleteAccount" }.count }

    @Test func emailDeleteAsksAgainAfterAWrongCodeThenDeletes() async throws {
        let home = emailHome()
        let run = Task { await home.deleteAccount() }
        await settle { home.asksForEmailCode }
        try #require(home.asksForEmailCode)
        #expect(home.asksForEmailCode)
        #expect(home.emailCodePurpose == .delete)
        #expect(home.emailCodeHint == nil)
        home.answerEmailCode("000000")
        await settle { home.asksForEmailCode }
        try #require(home.asksForEmailCode)
        #expect(home.emailCodeHint == "That code didn't match. Try again.")
        #expect(home.leaving == .delete)
        home.answerEmailCode("123 456")
        await run.value
        #expect(service.account == .signedOut)
        #expect(home.leaveLine == nil)
        #expect(home.leaving == nil)
        #expect(service.calls.contains("emailReauthFinish:123456"))
    }

    /// App Review's account: no email comes, and the fixed code from the review notes works.
    @Test func reviewAccountDeletesWithItsFixedCode() async throws {
        let home = emailHome(code: "731942")
        let run = Task { await home.deleteAccount() }
        await settle { home.asksForEmailCode }
        try #require(home.asksForEmailCode)
        home.answerEmailCode("731942")
        await run.value
        #expect(service.account == .signedOut)
        #expect(service.calls.suffix(4) == ["deleteAccount", "emailReauthStart", "emailReauthFinish:731942", "deleteAccount"])
    }

    @Test func aCodeThatIsNotSixDigitsIsAskedAgainNeverSent() async throws {
        let home = emailHome()
        let run = Task { await home.deleteAccount() }
        await settle { home.asksForEmailCode }
        try #require(home.asksForEmailCode)
        home.answerEmailCode("12")
        await settle { home.asksForEmailCode }
        try #require(home.asksForEmailCode)
        #expect(home.emailCodeHint == "Enter the 6-digit code.")
        #expect(!service.calls.contains { $0.hasPrefix("emailReauthFinish") })
        home.answerEmailCode(nil)
        await run.value
        #expect(service.account.isReady)
        #expect(home.leaving == nil)
    }

    @Test func cancelAtTheCodeChangesNothing() async throws {
        let home = emailHome()
        let run = Task { await home.deleteAccount() }
        await settle { home.asksForEmailCode }
        try #require(home.asksForEmailCode)
        home.answerEmailCode(nil)
        await run.value
        #expect(service.account.isReady)
        #expect(home.leaving == nil)
        #expect(home.leaveLine == nil)
        #expect(!home.asksForEmailCode)
        #expect(deleteCalls() == 1)
    }

    /// A slow network: Cancel (or closing the Passport) while the code is being sent ends it at
    /// once, with no alert after and no line.
    @Test func cancelWhileTheCodeIsSentEndsAtOnce() async throws {
        let home = emailHome()
        service.script.delayOn["emailReauthStart"] = .seconds(30)
        let run = Task { await home.deleteAccount() }
        await settle { service.calls.contains("emailReauthStart") }
        try #require(service.calls.contains("emailReauthStart"))
        home.cancelDelete()
        let started = ContinuousClock.now
        await run.value
        #expect(ContinuousClock.now - started < .seconds(10))
        #expect(home.leaving == nil)
        #expect(home.leaveLine == nil)
        #expect(!home.asksForEmailCode)
        #expect(service.account.isReady)
    }

    /// Closing the Passport while the code is checked: the account stays; nothing is deleted
    /// without the person still there.
    @Test func closingWhileTheCodeIsCheckedNeverDeletes() async throws {
        let home = emailHome()
        let run = Task { await home.deleteAccount() }
        await settle { home.asksForEmailCode }
        try #require(home.asksForEmailCode)
        service.script.delayOn["emailReauthFinish"] = .seconds(30)
        home.answerEmailCode("123456")
        await settle { service.calls.contains("emailReauthFinish:123456") }
        try #require(service.calls.contains("emailReauthFinish:123456"))
        home.closing()
        await run.value
        #expect(service.account.isReady)
        #expect(deleteCalls() == 1)
        #expect(home.leaving == nil)
    }

    @Test func aCodeThatCantBeSentSaysSoAndTheScreenStaysUsable() async throws {
        let home = emailHome()
        service.script.failOn["emailReauthStart"] = .offline
        await home.deleteAccount()
        #expect(home.leaveLine == "Messages can't be reached right now.")
        #expect(home.leaving == nil)
        #expect(!home.asksForEmailCode)
        // Again, with the network back: it asks for the code.
        let run = Task { await home.deleteAccount() }
        await settle { home.asksForEmailCode }
        try #require(home.asksForEmailCode)
        #expect(home.leaveLine == nil)
        home.answerEmailCode("123456")
        await run.value
        #expect(service.account == .signedOut)
    }

    /// Closed before Delete Account began (the Passport went as the confirmation was tapped):
    /// nothing is asked of the server.
    @Test func closedBeforeItBeginsAsksNothing() async throws {
        let home = home()
        service.script.needsReauth = false
        home.closing()
        await home.deleteAccount()
        #expect(deleteCalls() == 0)
        #expect(service.account.isReady)
        #expect(home.leaving == nil)
    }

    /// Set Up on This iPhone and Delete Account share the code alert: one at a time.
    @Test func setUpAndDeleteNeverShareTheAlert() async throws {
        let home = emailHome()
        service.script.setUpNeedsReauth = true
        let setUp = Task { await home.setUpAgain() }
        await settle { home.asksForEmailCode }
        try #require(home.asksForEmailCode)
        #expect(home.emailCodePurpose == .setUp)
        await home.deleteAccount()
        #expect(deleteCalls() == 0)
        #expect(home.asksForEmailCode)
        home.answerEmailCode(nil)
        await setUp.value
        #expect(!home.isSettingUpAgain)
        #expect(!home.asksForEmailCode)
    }

    /// Closing while a wrong code is about to be asked again: no alert comes up for no one.
    @Test func closingWhileAskingAgainEndsTheStep() async throws {
        let home = emailHome()
        service.script.setUpNeedsReauth = true
        let setUp = Task { await home.setUpAgain() }
        await settle { home.asksForEmailCode }
        try #require(home.asksForEmailCode)
        home.answerEmailCode("000000")
        await settle { home.emailCodeHint != nil }
        try #require(home.emailCodeHint != nil)
        home.closing()
        await setUp.value
        #expect(!home.asksForEmailCode)
        #expect(!home.isSettingUpAgain)
        #expect(home.setUpLine == nil)
    }

    @Test func tooManyWrongCodesEndWithTheLine() async throws {
        let home = emailHome()
        service.script.failOn["emailReauthFinish"] = .server(code: "email_code_expired")
        let run = Task { await home.deleteAccount() }
        await settle { home.asksForEmailCode }
        try #require(home.asksForEmailCode)
        home.answerEmailCode("123456")
        await run.value
        #expect(home.leaveLine == "That code has expired. Tap Delete Account for a new one.")
        #expect(home.leaving == nil)
        #expect(service.account.isReady)
    }

}

@MainActor
@Suite struct PassportFoundTests {
    let service = PassportFixtureService.signedIn()
    let k = PassportFixtureService.fingerprint

    private func found(_ handle: String, _ source: PassportFoundModel.Source, k: String? = PassportFixtureService.fingerprint) -> PassportFoundModel {
        PassportFoundModel(code: PassportCode(handle: handle, k: k), source: source, service: service, isOnline: { true })
    }

    /// A scan still verifies underneath (no seal on the card: add-friends-redesign §3.4); a link
    /// never does.
    @Test func aScanVerifies_aLinkNever() async {
        let scan = found("ben", .scan)
        await scan.check()
        #expect(scan.isVerified)
        #expect(scan.actionTitle == "Add")
        #expect(scan.shownName == "Ben")
        #expect(scan.subtitle == "@ben")
        #expect(scan.line == nil)
        let link = found("ben", .link)
        await link.check()
        #expect(!link.isVerified)
        #expect(link.actionTitle == "Add")
        let bare = found("ben", .scan, k: nil)
        await bare.check()
        #expect(!bare.isVerified)
    }

    /// Every verdict in plain words with its one next step: a code that doesn't match offers Scan
    /// Again and never Add; a key change is the conversation's to show, except the scan that
    /// matched the new key.
    @Test func everyVerdictHasItsWordsAndAction() async {
        let cases: [(String, PassportFoundModel.Source, String?, String?)] = [
            ("ana", .scan, "Message", nil),
            ("mia", .scan, "Accept", "Mia's identity changed."),
            ("mia", .link, nil, "Mia's identity changed."),
            ("sam", .scan, "Message", nil),
            ("eve", .scan, "Scan Again", "This code doesn't match @eve."),
            ("newbie", .scan, "Try Again", "@newbie can't get messages yet."),
            ("max", .scan, "Unblock", "You blocked @max."),
            ("ghost", .scan, nil, "This code no longer works."),
        ]
        for (handle, source, action, line) in cases {
            let model = found(handle, source)
            await model.check()
            #expect(model.actionTitle == action, "\(handle)")
            #expect(model.line == line, "\(handle)")
        }
    }

    @Test func aTypedHandleNobodyHasOffersTheLink() async {
        let model = found("ghost", .search, k: nil)
        await model.check()
        #expect(model.line == "No account found for @ghost.")
        #expect(model.offersInvite)
        #expect(!model.canRetry)
    }

    @Test func failuresRetryAtMostThreeTimes() async {
        let model = found("ben", .scan)
        service.script.nextFailure = .offline
        await model.check()
        #expect(model.line == "Messages can't be reached right now.")
        for _ in 0..<3 {
            #expect(model.canRetry)
            service.script.nextFailure = .offline
            await model.retry()
        }
        #expect(!model.canRetry)
        let limited = found("ben", .scan)
        service.script.nextFailure = .rateLimited(retryAfter: 60)
        await limited.check()
        #expect(limited.line == "Too many searches. Try again in a minute.")
        #expect(!limited.canRetry)
    }

    /// Add answers on the card (owner, 2026-12-07: no jump into the chat): "Requested", then
    /// Message opens the conversation. The number goes back only from a scan.
    @Test func addStaysOnTheCard_andSendsTheNumberOnlyFromAScan() async {
        let scan = found("ben", .scan)
        await scan.check()
        #expect(await scan.act(n: "nnn") == nil)
        #expect(scan.subtitle == "@ben · Requested")
        #expect(scan.actionTitle == "Message")
        #expect(await scan.act(n: nil) == "conversation-ben")
        let link = found("eve", .link, k: nil)
        service.script.people["eve"]?.state = .new
        await link.check()
        #expect(await link.act(n: "nnn") == nil)
        #expect(service.calls.filter { $0.hasPrefix("add") } == ["add:ben:n", "add:eve:-"])
    }

    /// Someone who already asked: the card accepts their request, then says Friends with Message.
    @Test func theirRequestIsAcceptedOnTheCard() async {
        let model = found("leo", .link, k: nil)
        await model.check()
        #expect(model.actionTitle == "Accept")
        #expect(await model.act(n: nil) == nil)
        #expect(model.subtitle == "Friends", "no name: the username is the title")
        #expect(model.actionTitle == "Message")
        #expect(await model.act(n: nil) == "00000000-0000-7000-8000-000000000101")
    }

    /// A link never changes trust: a changed identity's Message opens the conversation without an
    /// add (which would accept the new key unseen); with no conversation there is no button.
    @Test func aLinkNeverAcceptsAChangedIdentity() async {
        service.script.people["mia"]?.friend.conversationID = "conversation-mia"
        let model = found("mia", .link)
        await model.check()
        #expect(model.actionTitle == "Message")
        #expect(await model.act(n: nil) == "conversation-mia")
        #expect(!service.calls.contains { $0.hasPrefix("add:") })
        service.script.people["mia"]?.friend.conversationID = nil
        let bare = found("mia", .link)
        await bare.check()
        #expect(bare.actionTitle == nil)
        #expect(bare.line == "Mia's identity changed.")
    }

    /// Accept on a scanned code of someone who asked still verifies them.
    @Test func aScannedAcceptStillVerifies() async {
        service.script.people["leo"]?.verified = true
        let model = found("leo", .scan)
        await model.check()
        #expect(model.actionTitle == "Accept")
        _ = await model.act(n: "nnn")
        #expect(service.calls.contains { $0.hasPrefix("accept:") })
        #expect(service.calls.contains("add:leo:n"))
    }

    @Test func unblockChecksAgain() async {
        let model = found("max", .scan)
        await model.check()
        #expect(await model.act(n: nil) == nil)
        #expect(model.actionTitle == "Message")
    }

    @Test func aRefusedAddSaysSo() async {
        let model = found("ben", .scan)
        await model.check()
        service.script.nextFailure = .notAllowed
        #expect(await model.act(n: nil) == nil)
        #expect(model.line == "Couldn't add @ben.")
    }
}

/// The fences the code review asked for.
@MainActor
@Suite struct PassportFlowFenceTests {
    let service = PassportFixtureService()
    let authorizer = ScriptedAuthorizer()

    private func flow() -> PassportFlow {
        PassportFlow(service: service, authorizer: authorizer, environment: .dev, isOnline: { true }, defaults: .passportTest())
    }

    private func settle(_ condition: @MainActor () -> Bool) async {
        for _ in 0..<400 where !condition() { try? await Task.sleep(for: .milliseconds(5)) }
    }

    @Test func aClosedPassportRaisesNoSystemSheet() async {
        service.script.delay = .milliseconds(40)
        let flow = flow()
        async let signIn: Void = flow.continueWithApple()
        try? await Task.sleep(for: .milliseconds(10))
        flow.closing()
        await signIn
        #expect(authorizer.log.isEmpty)
        #expect(flow.failure == nil)
        #expect(service.account == .signedOut)
        // Open again: it works.
        flow.opened()
        service.script.delay = .zero
        await flow.continueWithApple()
        #expect(authorizer.log == ["apple"])
    }

    @Test func aPrintDoesNotOutliveItsSession() async {
        let flow = flow()
        await flow.continueWithApple()
        flow.setHandleText("zoe")
        await settle { flow.handleStatus == .available }
        await flow.setHandle()
        #expect(flow.stage == .print)
        // The session ends mid-print; an existing account then signs in.
        try? await service.signOut()
        await settle { flow.stage == .offer }
        service.script.existingHandle = "abe"
        var signedUp = false
        flow.onSignedUp = { signedUp = true }
        await flow.continueWithApple()
        #expect(flow.stage == .home)
        flow.finishPrint()
        #expect(!signedUp)
    }

    @Test func foundCardClosedMeansNoConversation() async {
        let signedIn = PassportFixtureService.signedIn()
        let model = PassportFoundModel(code: PassportCode(handle: "ana"), source: .link, service: signedIn, isOnline: { true })
        await model.check()
        signedIn.script.delay = .milliseconds(30)
        async let result = model.act(n: nil)
        try? await Task.sleep(for: .milliseconds(5))
        model.dismissed()
        #expect(await result == nil)
    }

    @Test func aFailedAcceptOpensNothing() async {
        let signedIn = PassportFixtureService.signedIn()
        let home = PassportHomeModel(service: signedIn, authorizer: authorizer, environment: .dev, isOnline: { true })
        signedIn.script.nextFailure = .offline
        #expect(await home.accept(home.incomingRequests[0]) == false)
        #expect(await home.accept(home.incomingRequests[0]))
    }
}
