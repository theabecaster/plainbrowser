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

    /// The intro's step says where setup stands, and Check Again asks the engine to wait again.
    @Test func theIntroSaysSetupAndChecksAgain() throws {
        let service = PassportFixtureService.signedIn()
        let account = try #require(service.account.account)
        service.show(.settingUp(account), setup: .keyMissing)
        let flow = flow(service)
        #expect(flow.stage == .home)
        #expect(flow.setup == .keyMissing)
        flow.checkSetupAgain()
        #expect(service.calls.contains("retrySetup"))
        #expect(flow.setup == .waitingForKey)
        service.show(.ready(account))
        #expect(flow.setup == nil)
    }

    #if os(iOS)
    /// Add a Friend from Messages while this phone sets up opens the Passport on its setup rows.
    @Test func addAFriendWaitsOnSetup() throws {
        let service = PassportFixtureService.signedIn()
        let account = try #require(service.account.account)
        service.show(.settingUp(account), setup: .waitingForKey)
        let coordinator = PassportCoordinator(service: service, authorizer: authorizer, environment: .dev)
        coordinator.open(.addFriend)
        #expect(coordinator.path.isEmpty)
        service.show(.ready(account))
        coordinator.open(.addFriend)
        #expect(coordinator.path == [.addFriend])
    }
    #endif

    /// "Update Plain to use Messages." comes with its button.
    @Test func updateRequiredOffersTheUpdate() {
        let service = PassportFixtureService()
        service.show(.updateRequired)
        let flow = flow(service)
        #expect(flow.isUpdateRequired)
        #expect(flow.stage == .stopped(PassportFailure.updateRequired.line ?? ""))
    }
}
