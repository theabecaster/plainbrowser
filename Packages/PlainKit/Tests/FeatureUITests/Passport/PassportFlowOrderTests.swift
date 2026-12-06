import BrowserCore
import Foundation
import Messages
import Testing
@testable import FeatureUI

/// The sign-in's async order, against a fixture whose account events land after the call
/// returns, as the engine's do (`MessagesService`'s pump runs after the call): one tap reaches
/// the profile, a username is sent once, and the name Apple sent survives every way of leaving
/// the profile before it is saved.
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

    private var accountID: String { "00000000-0000-7000-8000-000000000001" }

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
        // The name goes once the keys are made.
        await settle { service.profile.name == "Abraham Gonzalez" }
        #expect(service.profile.name == "Abraham Gonzalez")
        await settle { AppleNameMemory.name(account: accountID, defaults: defaults) == nil }
        #expect(AppleNameMemory.name(account: accountID, defaults: defaults) == nil)
    }

    // MARK: The name, however the profile is left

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
        let second = flow()
        #expect(second.nameText == "Kai Lee")
        #expect(second.handleText == "kai")
        second.setNameText("")
        second.closing()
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

    /// A username saved, then the app killed before the keys were made: the next Passport that
    /// finds the account ready with no name saves the kept one.
    @Test func aLaterPassportSavesTheKeptName() async {
        AppleNameMemory.remember("Abraham Gonzalez", account: accountID, defaults: defaults)
        let ready = PassportFixtureService.signedIn(name: "")
        _ = flow(on: ready)
        await settle { ready.profile.name == "Abraham Gonzalez" }
        #expect(ready.profile.name == "Abraham Gonzalez")
        await settle { AppleNameMemory.name(account: accountID, defaults: defaults) == nil }
        #expect(AppleNameMemory.name(account: accountID, defaults: defaults) == nil)
    }

    /// An account that has its own name keeps it: the kept one is dropped, never sent.
    @Test func anAccountWithANameKeepsIt() async {
        AppleNameMemory.remember("Abraham Gonzalez", account: accountID, defaults: defaults)
        let ready = PassportFixtureService.signedIn(name: "Abe")
        _ = flow(on: ready)
        try? await Task.sleep(for: .milliseconds(50))
        #expect(ready.profile.name == "Abe")
        #expect(!ready.calls.contains("setProfile"))
        #expect(AppleNameMemory.name(account: accountID, defaults: defaults) == nil)
    }

    /// A save that fails keeps the name for the next try.
    @Test func aFailedSaveKeepsTheName() async {
        AppleNameMemory.remember("Abraham Gonzalez", account: accountID, defaults: defaults)
        let ready = PassportFixtureService.signedIn(name: "")
        ready.script.nextFailure = .offline
        _ = flow(on: ready)
        await settle { ready.calls.contains("setProfile") }
        try? await Task.sleep(for: .milliseconds(30))
        #expect(ready.profile.name.isEmpty)
        #expect(AppleNameMemory.name(account: accountID, defaults: defaults) == "Abraham Gonzalez")
        _ = flow(on: ready)
        await settle { ready.profile.name == "Abraham Gonzalez" }
        #expect(ready.profile.name == "Abraham Gonzalez")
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
