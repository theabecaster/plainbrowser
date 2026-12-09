import BrowserCore
import Foundation
import Messages
import Testing
@testable import FeatureUI

/// A new phone setting up Messages (docs/research/messages-review-2026-12-06.md N4): the intro,
/// the Passport and Add a Friend say it and wait on it; and the Update button (§4).
@MainActor
struct PassportSetupTests {
    let authorizer = ScriptedAuthorizer()

    private func flow(_ service: PassportFixtureService) -> PassportFlow {
        PassportFlow(service: service, authorizer: authorizer, environment: .dev, isOnline: { true }, defaults: .passportTest())
    }

    /// The Passport's setup covers publishing too: Add a Friend, Scan and Share wait on all of it.
    @Test func theHomeSaysSetupWhilePublishing() throws {
        let service = PassportFixtureService.signedIn()
        let account = try #require(service.account.account)
        service.show(.settingUp(account), setup: .publishing)
        let home = PassportHomeModel(service: service, authorizer: authorizer, environment: .dev, isOnline: { true })
        #expect(home.setup == .publishing)
        #expect(home.setupStep == nil, "the choice rows are for the steps that need one")
        service.show(.ready(account))
        #expect(home.setup == nil)
    }

    /// The intro's step says where setup stands, and Start Fresh there replaces the key
    /// (docs/research/new-device-keys.md §3.2).
    @Test func theIntroSaysSetupAndStartsFresh() async throws {
        let service = PassportFixtureService.signedIn()
        let account = try #require(service.account.account)
        service.show(.settingUp(account), setup: .keyMissing)
        let flow = flow(service)
        #expect(flow.stage == .home)
        #expect(flow.setup == .keyMissing)
        await flow.startFresh()
        #expect(service.calls.contains("replaceAccountKey"))
        #expect(!flow.startFreshFailed && !flow.isStartingFresh)
        #expect(flow.setup == nil)
    }

    /// Start Fresh in the intro behind a stale sign-in: the line says to try again; the choice
    /// stays.
    @Test func theIntrosStartFreshSaysWhenItFailed() async throws {
        let service = PassportFixtureService.signedIn()
        let account = try #require(service.account.account)
        service.show(.settingUp(account), setup: .keyMissing)
        service.script.setUpNeedsReauth = true
        let flow = flow(service)
        await flow.startFresh()
        #expect(flow.startFreshFailed)
        #expect(flow.setup == .keyMissing)
    }

    /// Start Fresh from outside the Passport (the Messages list, Site Comments) puts the
    /// confirmation up; nothing is replaced before it is answered.
    @Test func askingToStartFreshOnlyAsks() throws {
        let service = PassportFixtureService.signedIn()
        let account = try #require(service.account.account)
        service.show(.settingUp(account), setup: .keyMissing)
        let home = PassportHomeModel(service: service, authorizer: authorizer, environment: .dev, isOnline: { true })
        #expect(!home.asksStartFresh)
        home.askStartFresh()
        #expect(home.wantsStartFresh && !home.asksStartFresh, "the confirmation waits for the sheet")
        home.showStartFreshIfWanted()
        #expect(home.asksStartFresh && !home.wantsStartFresh)
        #expect(!service.calls.contains("replaceAccountKey"))
        // The key came meanwhile: nothing left to ask.
        home.asksStartFresh = false
        home.askStartFresh()
        service.show(.ready(account))
        home.showStartFreshIfWanted()
        #expect(!home.asksStartFresh)
    }

    /// The ask is busy, not broken: it turns a spinner, has its words, and is no wait.
    @Test func theAskLooksAlive() {
        #expect(ChatSetup.keyMissing.isBusy && !ChatSetup.keyMissing.waits)
        #expect(ChatSetup.publishing.isBusy && ChatSetup.waitingForKey.isBusy)
        #expect(!ChatSetup.tooManyDevices.isBusy)
        #expect(MessagesWording.startFreshWarning(isPad: false).contains("iPhone"))
        #expect(MessagesWording.startFreshWarning(isPad: true).contains("iPad"))
    }

    /// "Update Plain to use Messages." comes with its button.
    @Test func updateRequiredOffersTheUpdate() {
        let service = PassportFixtureService()
        service.show(.updateRequired)
        let flow = flow(service)
        #expect(flow.isUpdateRequired)
        #expect(flow.stage == .stopped(PassportFailure.updateRequired.line ?? ""))
    }
}
