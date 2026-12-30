import BrowserCore
import Foundation
import Messages
import Testing
@testable import FeatureUI

@MainActor
struct PassportLifecycleTests {
    let authorizer = ScriptedAuthorizer()

    private func flow(_ service: PassportFixtureService) -> PassportFlow {
        PassportFlow(service: service, authorizer: authorizer, environment: .dev, isOnline: { true }, defaults: .passportTest())
    }

    /// Apple's sheet, then the same call again.
    @Test func setUpAgainReauthenticatesThenRetries() async throws {
        let service = PassportFixtureService.signedIn()
        let account = try #require(service.account.account)
        service.show(.settingUp(account), setup: .keyMissing)
        service.script.setUpNeedsReauth = true
        let home = PassportHomeModel(service: service, authorizer: authorizer, environment: .dev, isOnline: { true })
        #expect(home.setupStep == .keyMissing)
        await home.setUpAgain()
        #expect(service.calls.filter { $0 == "replaceAccountKey" }.count == 2)
        #expect(service.calls.contains("reauthApple"))
        #expect(home.setUpFailure == nil)
        #expect(service.account.isReady)
        #expect(home.setupStep == nil)
    }

    @Test func keepWaitingWaitsAgain() throws {
        let service = PassportFixtureService.signedIn()
        let account = try #require(service.account.account)
        service.show(.settingUp(account), setup: .keyMissing)
        let home = PassportHomeModel(service: service, authorizer: authorizer, environment: .dev, isOnline: { true })
        home.keepWaiting()
        #expect(service.calls.contains("retrySetup"))
        #expect(home.setupStep == .waitingForKey)
    }

    /// Back reaches Apple and stays there.
    @Test func signInAgainSaysWhyAndOffersTheOriginalMethod() {
        let service = PassportFixtureService()
        service.show(.signInAgain, end: .replaced, method: .email)
        let flow = flow(service)
        #expect(flow.stage == .email)
        #expect(flow.endLine == "Messages were reset on another device.")
        flow.closeEmail()
        #expect(flow.stage == .offer)
    }

    /// Not from comparing the words: a plain sign-in again has a note and no end line; a fresh
    /// offer has neither.
    @Test func linesFollowTheSessionNotTheWords() {
        let again = PassportFixtureService()
        again.show(.signInAgain, method: .email)
        let asked = flow(again)
        #expect(asked.endLine == nil)
        #expect(asked.offerNote == "Sign in again to use Messages.")
        let fresh = flow(PassportFixtureService())
        #expect(fresh.endLine == nil)
        #expect(fresh.offerNote == nil)
        let deleted = PassportFixtureService()
        deleted.show(.signedOut, end: .accountDeleted)
        #expect(flow(deleted).endLine == "Your account was deleted from another device.")
    }

    /// Closing clears it.
    @Test func deletedElsewhereIsSaidOnce() {
        let service = PassportFixtureService()
        service.show(.signedOut, end: .accountDeleted)
        let flow = flow(service)
        #expect(flow.offerLine == "Your account was deleted from another device.")
        flow.closing()
        #expect(service.calls.contains("clearSessionEnd"))
    }

    /// Cancel keeps the device as it was.
    @Test func anotherAccountAsksBeforeErasing() async {
        let service = PassportFixtureService()
        service.show(.signInAgain, method: .email)
        let flow = flow(service)
        flow.setEmailText("ana@example.com")
        await flow.sendCode()
        service.script.nextFailure = .differentAccount
        // The sixth digit sends the code.
        flow.setCodeText("123456")
        for _ in 0..<100 where !flow.asksAccountSwitch { try? await Task.sleep(for: .milliseconds(20)) }
        #expect(flow.asksAccountSwitch)
        await flow.cancelAccountSwitch()
        #expect(!flow.asksAccountSwitch)
        #expect(service.calls.contains("cancelAccountSwitch"))
        #expect(service.account == .signInAgain)
    }
}
