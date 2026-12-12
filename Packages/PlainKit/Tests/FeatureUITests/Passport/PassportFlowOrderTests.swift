import BrowserCore
import Foundation
import Messages
import Testing
@testable import FeatureUI

/// The sign-in's async order, against a fixture whose account events land after the call
/// returns, as the engine's do (`MessagesService`'s pump runs after the call): one tap reaches
/// the profile, a username is sent once, the name Apple sent survives every way of leaving
/// the profile before it is saved, and a returning account's name comes from the account.
@MainActor
@Suite struct PassportFlowOrderTests {
    let service = PassportFixtureService()
    let authorizer = ScriptedAuthorizer()
    let defaults = UserDefaults.passportTest()

    init() {
        service.script.accountDelay = .milliseconds(120)
    }

    private func flow(on service: PassportFixtureService? = nil, sessionWait: Duration = .seconds(5)) -> PassportFlow {
        PassportFlow(
            service: service ?? self.service, authorizer: authorizer, environment: .dev, isOnline: { true }, defaults: defaults,
            sessionWait: sessionWait
        )
    }

    private func settle(_ condition: @MainActor () -> Bool) async {
        for _ in 0..<600 where !condition() { try? await Task.sleep(for: .milliseconds(5)) }
    }

    // MARK: One tap

    /// Owner's Duo, 2026-12-05: Apple said yes, the offer came back, a second tap reached the
    /// profile. The flow now waits for the account event: one tap, one sheet, the profile.
    @Test func appleWithALateAccountReachesTheProfileInOneTap() async {
        let flow = flow()
        await flow.continueWithApple()
        #expect(flow.stage == .handle)
        #expect(flow.formPhase == .profile)
        #expect(flow.busy == nil)
        #expect(flow.failure == nil)
        #expect(flow.nameText == "Abraham Gonzalez")
        #expect(flow.handleText == "abraham")
        #expect(authorizer.log == ["apple"])
        #expect(service.calls.filter { $0 == "signInWithApple" }.count == 1)
    }

    @Test func emailWithALateAccountReachesTheProfileAtTheSixthDigit() async {
        let flow = flow()
        flow.startEmail()
        flow.setEmailText("ana@example.com")
        await flow.sendCode()
        flow.setCodeText("123456")
        await settle { flow.busy == nil && flow.stage != .email }
        #expect(flow.stage == .handle)
        #expect(flow.emailStep == .address)
        #expect(flow.codeText.isEmpty)
        #expect(service.calls.filter { $0.hasPrefix("emailSignInFinish") } == ["emailSignInFinish:123456"])
    }

    /// A returning account comes back while its keys are made: straight in, said once.
    @Test func aReturningAccountIsSignedInOnce() async {
        service.script.existingHandle = "abe"
        let flow = flow()
        var signedIn = 0
        flow.onSignedIn = { signedIn += 1 }
        await flow.continueWithApple()
        #expect(flow.stage == .home)
        await settle { service.account.isReady }
        try? await Task.sleep(for: .milliseconds(50))
        #expect(signedIn == 1)
        #expect(flow.stage == .home)
    }

    /// An event later than the wait: no failure line, and the flow follows it when it lands.
    @Test func anEventPastTheWaitStillMovesOn() async {
        service.script.accountDelay = .milliseconds(300)
        let flow = flow(sessionWait: .milliseconds(40))
        await flow.continueWithApple()
        #expect(flow.failure == nil)
        await settle { flow.stage == .handle }
        #expect(flow.stage == .handle)
        #expect(flow.nameText == "Abraham Gonzalez")
    }

    /// A returning account whose event lands after the wait: straight in all the same, once,
    /// keeping the delivery ticket prepared when authentication started.
    @Test func aReturningAccountPastTheWaitIsSignedInOnce() async {
        service.script.existingHandle = "abe"
        service.script.accountDelay = .milliseconds(200)
        let flow = flow(sessionWait: .milliseconds(40))
        var gate = IntentGate()
        var prepareCount = 0
        var deliveredCount = 0
        var appliedPane = false
        var fallbackSignedIn = 0
        flow.prepareSignedIn = {
            prepareCount += 1
            let ticket = gate.ticket()
            return {
                deliveredCount += 1
                if gate.isCurrent(ticket) { appliedPane = true }
            }
        }
        flow.onSignedIn = { fallbackSignedIn += 1 }
        await flow.continueWithApple()
        #expect(prepareCount == 1)
        #expect(deliveredCount == 0)
        #expect(fallbackSignedIn == 0)
        // Pane choice changes after authentication starts and while waiting past `sessionWait`.
        gate.request()
        await settle { service.account.isReady && deliveredCount == 1 }
        try? await Task.sleep(for: .milliseconds(40))
        #expect(flow.stage == .home)
        #expect(prepareCount == 1)
        #expect(deliveredCount == 1)
        #expect(fallbackSignedIn == 0)
        #expect(!appliedPane)
    }

    /// An email sign-in whose event lands after the wait: the code part closes when it does.
    @Test func anEmailEventPastTheWaitClosesTheCode() async {
        service.script.accountDelay = .milliseconds(200)
        let flow = flow(sessionWait: .milliseconds(30))
        flow.startEmail()
        flow.setEmailText("ana@example.com")
        await flow.sendCode()
        flow.setCodeText("123456")
        await settle { flow.stage == .handle }
        #expect(flow.emailStep == .address)
        #expect(flow.codeText.isEmpty)
        try? await service.signOut()
        await settle { flow.stage != .handle }
        #expect(flow.stage == .offer)
    }

    // MARK: The username

    /// The username's event lands late too: Continue stays busy until it does, a second tap
    /// sends nothing, and the print follows.
    @Test func aUsernameIsSentOnce() async {
        let flow = flow()
        await flow.continueWithApple()
        flow.setHandleText("zoe")
        await settle { flow.handleStatus == .available }
        async let first: Void = flow.setHandle()
        await settle { flow.busy == .handle }
        await flow.setHandle()
        await first
        #expect(flow.stage == .print)
        #expect(service.calls.filter { $0.hasPrefix("setHandle") } == ["setHandle:zoe"])
        // Apple's name is the account's (the engine keeps it with the session): nothing to send.
        #expect(service.profile.name == "Abraham Gonzalez")
        #expect(!service.calls.contains("setProfile"))
    }

    /// A name typed on the profile is saved to the account before the username.
    @Test func aTypedNameIsSavedWithTheUsername() async {
        let flow = flow()
        await flow.continueWithApple()
        flow.setNameText("Kai Lee")
        flow.setHandleText("zoe")
        await settle { flow.handleStatus == .available }
        await flow.setHandle()
        #expect(service.profile.name == "Kai Lee")
        #expect(service.calls.filter { $0 == "setProfile" || $0.hasPrefix("setHandle") } == ["setProfile", "setHandle:zoe"])
    }

    /// The username's event later than the wait: Continue stays busy until it lands, and a tap
    /// meanwhile sends nothing.
    @Test func aUsernamePastTheWaitIsSentOnce() async {
        let flow = flow(sessionWait: .milliseconds(40))
        await flow.continueWithApple()
        await settle { flow.stage == .handle }
        flow.setHandleText("zoe")
        await settle { flow.handleStatus == .available }
        service.script.accountDelay = .milliseconds(250)
        await flow.setHandle()
        #expect(flow.busy == .handle)
        #expect(!flow.canSetHandle)
        // The fields stay as they were sent.
        flow.setHandleText("zed")
        flow.setNameText("Zed")
        #expect(flow.handleText == "zoe")
        #expect(flow.nameText == "Abraham Gonzalez")
        await flow.setHandle()
        await settle { flow.stage == .print }
        #expect(flow.busy == nil)
        #expect(service.calls.filter { $0.hasPrefix("setHandle") } == ["setHandle:zoe"])
    }

    /// The code being checked stays as it was sent: a paste meanwhile is not taken for it.
    @Test func theCodeIsFrozenWhileChecked() async {
        let flow = flow()
        flow.startEmail()
        flow.setEmailText("ana@example.com")
        await flow.sendCode()
        service.script.delay = .milliseconds(80)
        flow.setCodeText("111111")
        await settle { flow.busy == .code }
        flow.setCodeText("123456")
        #expect(flow.codeText == "111111")
        await settle { flow.busy == nil }
        #expect(flow.failure == .codeWrong)
        // Fixed after the answer: the sixth digit sends it.
        service.script.delay = .zero
        flow.setCodeText("123456")
        await settle { flow.stage == .handle }
        #expect(flow.stage == .handle)
    }

    // MARK: The name, however the profile is left

    /// An Apple sheet whose sign-in failed leaves no name for the email account that follows
    /// (it may be someone else's).
    @Test func aFailedAppleSignInLendsNoNameToEmail() async {
        service.script.signUpsClosed = true
        let flow = flow()
        await flow.continueWithApple()
        #expect(flow.failure == .signUpsClosed)
        service.script.signUpsClosed = false
        flow.startEmail()
        flow.setEmailText("bob@example.com")
        await flow.sendCode()
        flow.setCodeText("123456")
        await settle { flow.stage == .handle }
        #expect(flow.nameText.isEmpty)
        #expect(flow.handleText.isEmpty)
        let other = self.flow()
        #expect(other.nameText.isEmpty)
    }

    /// One account's profile, its session ended, another account signs in: its profile starts
    /// empty.
    @Test func anotherAccountStartsItsOwnProfile() async {
        let flow = flow()
        await flow.continueWithApple()
        flow.setHandleText("abe2")
        try? await service.signOut()
        await settle { flow.stage == .offer }
        service.script.accountID = "00000000-0000-7000-8000-000000000002"
        flow.startEmail()
        flow.setEmailText("bob@example.com")
        await flow.sendCode()
        flow.setCodeText("123456")
        await settle { flow.stage == .handle }
        #expect(flow.nameText.isEmpty)
        #expect(flow.handleText.isEmpty)
        #expect(flow.handleStatus == .empty)
    }

    /// Not Now on the intro's profile, or the sheet swiped away: the next Passport opens on the
    /// profile with Apple's name, though Apple sends it only once.
    @Test func theNameComesBackAfterTheProfileIsLeft() async {
        let first = flow()
        await first.continueWithApple()
        #expect(first.stage == .handle)
        first.closing()
        let next = flow()
        await settle { next.stage == .handle }
        #expect(next.nameText == "Abraham Gonzalez")
        #expect(next.handleText == "abraham")
    }

    /// A name typed on the profile, then left: kept too. A name cleared on purpose stays clear.
    @Test func aTypedNameIsKept_aClearedOneIsNot() async {
        authorizer.name = (nil, nil)
        let first = flow()
        await first.continueWithApple()
        first.setNameText("Kai Lee")
        first.closing()
        await settle { service.profile.name == "Kai Lee" }
        let second = flow()
        #expect(second.nameText == "Kai Lee")
        #expect(second.handleText == "kai")
        second.setNameText("")
        second.closing()
        await settle { service.profile.name.isEmpty }
        let third = flow()
        #expect(third.nameText.isEmpty)
    }

    /// The Passport closed while Apple's sheet was up: the sign-in still lands, and the next
    /// Passport has the name.
    @Test func closedDuringTheAppleSheet() async {
        service.script.delay = .milliseconds(60)
        let first = flow()
        async let signIn: Void = first.continueWithApple()
        await settle { authorizer.log == ["apple"] }
        first.closing()
        await signIn
        await settle { service.account.account != nil }
        let next = flow()
        #expect(next.stage == .handle)
        #expect(next.nameText == "Abraham Gonzalez")
    }

    /// A link cut the intro while Apple's sign-in was out: the link's Passport meets the account
    /// first, and still has the name from Apple's sheet.
    @Test func aPassportOpenedDuringTheSignInGetsTheName() async {
        let first = flow()
        async let signIn: Void = first.continueWithApple()
        await settle { authorizer.log == ["apple"] }
        first.closing()
        let second = flow()
        #expect(second.stage == .offer)
        await signIn
        await settle { second.stage == .handle }
        #expect(second.nameText == "Abraham Gonzalez")
        #expect(second.handleText == "abraham")
    }

    // MARK: A returning account's name (protocol §9A)

    /// The profile comes back with the account: straight in with its name, nothing asked.
    @Test func aReturningAccountComesBackWithItsName() async {
        service.script.existingHandle = "abe"
        service.script.restoredProfile = MessagesProfile(name: "Abe")
        authorizer.name = (nil, nil)
        let flow = flow()
        var signedIn = 0
        flow.onSignedIn = { signedIn += 1 }
        await flow.continueWithApple()
        await settle { signedIn == 1 }
        #expect(flow.stage == .home)
        #expect(service.profile.name == "Abe")
        #expect(!service.calls.contains("setProfile"))
    }

    /// No profile the device can read (its account key was replaced): the name, once, then in.
    @Test func aReturningAccountWithNoProfileIsAskedOnce() async {
        service.script.existingHandle = "abe"
        service.script.restoredProfile = MessagesProfile(needsName: true)
        authorizer.name = (nil, nil)
        let flow = flow()
        var signedIn = 0
        flow.onSignedIn = { signedIn += 1 }
        await flow.continueWithApple()
        await settle { flow.stage == .name }
        #expect(flow.formPhase == .profile)
        #expect(signedIn == 0)
        flow.setNameText("Abe G")
        // The name step never fills a username.
        #expect(flow.handleText.isEmpty)
        await flow.saveName()
        await settle { signedIn == 1 }
        #expect(flow.stage == .home)
        #expect(service.profile.name == "Abe G")
        #expect(!service.profile.needsName)
    }

    /// An empty name is an answer: in, and not asked again.
    @Test func anEmptyNameIsAnAnswer() async {
        service.script.existingHandle = "abe"
        service.script.restoredProfile = MessagesProfile(needsName: true)
        let flow = flow()
        await flow.continueWithApple()
        await settle { flow.stage == .name }
        await flow.saveName()
        await settle { flow.stage == .home }
        #expect(service.calls.contains("setProfile"))
        #expect(!service.profile.needsName)
    }

    /// Not Now on the name step (the intro's, or the sheet swiped away): declined, never asked
    /// again; the next Passport is the home.
    @Test func notNowOnTheNameStepAsksNoMore() async {
        service.script.existingHandle = "abe"
        service.script.restoredProfile = MessagesProfile(needsName: true)
        let first = flow()
        await first.continueWithApple()
        await settle { first.stage == .name }
        first.closing()
        await settle { !service.profile.needsName }
        #expect(service.calls.contains("declineProfileName"))
        #expect(!service.calls.contains("setProfile"))
        let next = flow()
        #expect(next.stage == .home)
    }

    // MARK: Before the session is read

    /// Continue with Email tapped while the engine still reads its session: the field opens.
    @Test func emailOpensWhileTheSessionLoads() {
        let loading = PassportFixtureService(account: .loading)
        let flow = flow(on: loading)
        #expect(flow.formPhase == .start)
        flow.startEmail()
        #expect(flow.stage == .email)
        #expect(flow.formPhase == .email)
    }
}
