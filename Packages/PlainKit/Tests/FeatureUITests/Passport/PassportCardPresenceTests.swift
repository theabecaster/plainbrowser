import BrowserCore
import Foundation
import Messages
import Testing
@testable import FeatureUI

/// The Passport card is the account's (owner, 2026-12-08): it shows only while there is an
/// account to print on it, never empty on a signed-out screen. Signed out, the sign-in page shows
/// what Messages is (`PassportFlow.art`), in every state that has no account.
@MainActor
@Suite struct PassportCardPresenceTests {
    private func flow(_ service: PassportFixtureService) -> PassportFlow {
        PassportFlow(service: service, authorizer: ScriptedAuthorizer(), environment: .dev, isOnline: { true }, defaults: .passportTest())
    }

    @Test func neverSignedIn_noCard() {
        let flow = flow(PassportFixtureService())
        #expect(flow.stage == .offer)
        #expect(flow.art == .conversation)
    }

    @Test func emailAndCode_noCard() {
        let flow = flow(PassportFixtureService())
        flow.startEmail()
        #expect(flow.stage == .email)
        #expect(flow.art == .conversation)
    }

    @Test func loading_noCard() {
        let service = PassportFixtureService()
        service.show(.loading)
        #expect(flow(service).art == .conversation)
    }

    @Test func sessionEndedByTheServer_noCard() {
        let service = PassportFixtureService()
        service.show(.signInAgain, end: .replaced, method: .apple)
        let flow = flow(service)
        #expect(flow.stage == .offer)
        #expect(flow.art == .conversation)
    }

    @Test func accountDeletedElsewhere_noCard() {
        let service = PassportFixtureService()
        service.show(.signedOut, end: .accountDeleted)
        #expect(flow(service).art == .conversation)
    }

    @Test func updateRequired_noCard() {
        let service = PassportFixtureService()
        service.show(.updateRequired)
        #expect(flow(service).art == .conversation)
    }

    @Test func banned_noCard() {
        let flow = flow(PassportFixtureService.banned())
        #expect(flow.art == .conversation)
    }

    @Test func newAccount_cardArrivesWithTheUsername() async {
        let service = PassportFixtureService()
        let flow = flow(service)
        #expect(flow.art == .conversation)
        await flow.continueWithApple()
        #expect(flow.stage == .handle)
        #expect(flow.art == .card)
    }

    @Test func signedIn_card() {
        let flow = flow(PassportFixtureService.signedIn())
        #expect(flow.stage == .home)
        #expect(flow.art == .card)
    }

    @Test func signedOutAfterSignedIn_cardGoes() async {
        let service = PassportFixtureService.signedIn()
        let flow = flow(service)
        #expect(flow.art == .card)
        try? await service.signOut()
        for _ in 0..<400 where flow.stage != .offer { try? await Task.sleep(for: .milliseconds(5)) }
        #expect(flow.stage == .offer)
        #expect(flow.art == .conversation)
    }

    @Test func sessionEndsWhileSignedIn_cardGoes() async {
        let service = PassportFixtureService.signedIn()
        let flow = flow(service)
        service.show(.signInAgain, end: .removed, method: .email)
        for _ in 0..<400 where flow.stage == .home { try? await Task.sleep(for: .milliseconds(5)) }
        #expect(flow.art == .conversation)
    }
}
