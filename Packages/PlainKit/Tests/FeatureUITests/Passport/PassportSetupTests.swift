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

    /// Start Fresh in the intro behind a stale sign-in, an emailed-code account: the intro asks
    /// for the emailed code in place (key-recovery-design §8.1 f), then starts fresh.
    @Test func theIntrosStartFreshAsksTheEmailedCodeInPlace() async throws {
        let service = PassportFixtureService.signedIn()
        let account = try #require(service.account.account)
        service.show(.settingUp(account), setup: .keyMissing, method: .email)
        service.script.setUpNeedsReauth = true
        let flow = flow(service)
        let starting = Task { await flow.startFresh() }
        // The flow waits on the code alert: it answers here, as the person would.
        for _ in 0..<10_000 where !flow.introAsksCode { await Task.yield() }
        #expect(flow.introAsksCode, "no code asked")
        #expect(service.calls.contains("emailReauthStart"))
        flow.answerIntroCode(service.script.emailCode)
        await starting.value
        #expect(!flow.introAsksCode)
        #expect(!flow.startFreshFailed && !flow.startFreshNeedsPassport)
        #expect(flow.setup == nil)
    }

    /// Cancel on that code: nothing failed, and the choice stays.
    @Test func cancellingTheIntrosEmailedCodeKeepsTheChoice() async throws {
        let service = PassportFixtureService.signedIn()
        let account = try #require(service.account.account)
        service.show(.settingUp(account), setup: .keyMissing, method: .email)
        service.script.setUpNeedsReauth = true
        let flow = flow(service)
        let starting = Task { await flow.startFresh() }
        for _ in 0..<10_000 where !flow.introAsksCode { await Task.yield() }
        #expect(flow.introAsksCode, "no code asked")
        flow.answerIntroCode(nil)
        await starting.value
        #expect(!flow.startFreshFailed)
        #expect(flow.setup == .keyMissing)
        #expect(!service.calls.contains(where: { $0.hasPrefix("emailReauthFinish") }))
    }

    /// The same with Sign in with Apple: Apple's sheet proves it there, and Start Fresh goes on.
    @Test func theIntrosStartFreshReauthenticatesWithApple() async throws {
        let service = PassportFixtureService.signedIn()
        let account = try #require(service.account.account)
        service.show(.settingUp(account), setup: .keyMissing, method: .apple)
        service.script.setUpNeedsReauth = true
        let flow = flow(service)
        await flow.startFresh()
        #expect(service.calls.contains("reauthApple"))
        #expect(!flow.startFreshFailed)
        #expect(flow.setup == nil)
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

    /// Start Fresh's confirmation and Delete Account's code alert share the screen: only one
    /// shows. While Delete Account asks for its code, neither a tap on Start Fresh nor one from
    /// the Messages list puts the confirmation up; nor does one while Delete's own confirmation
    /// is up.
    @Test func startFreshNeverAsksOverDeleteAccount() async throws {
        let service = PassportFixtureService.signedIn()
        let account = try #require(service.account.account)
        service.show(.settingUp(account), setup: .keyMissing, method: .email)
        service.script.emailCode = "123456"
        let home = PassportHomeModel(service: service, authorizer: authorizer, environment: .dev, isOnline: { true })
        home.askStartFresh()
        home.showStartFreshIfWanted(othersAsk: true)
        #expect(!home.asksStartFresh && !home.wantsStartFresh, "Delete's confirmation is up")
        home.startFreshTapped(othersAsk: true)
        #expect(!home.asksStartFresh, "a tap over Delete's confirmation asks nothing")
        let delete = Task { await home.deleteAccount() }
        for _ in 0..<2000 where !home.asksForEmailCode { try? await Task.sleep(for: .milliseconds(5)) }
        try #require(home.asksForEmailCode)
        home.startFreshTapped()
        #expect(!home.asksStartFresh)
        home.askStartFresh()
        home.showStartFreshIfWanted()
        #expect(!home.asksStartFresh)
        home.answerEmailCode(nil)
        await delete.value
        #expect(service.account.account == account, "a cancel never deletes")
        #expect(home.leaving == nil)
        home.startFreshTapped()
        #expect(home.asksStartFresh, "free again once Delete Account is cancelled")
    }

    /// The ask is busy, not broken: it turns a spinner, has its words, and is no wait.
    @Test func theAskLooksAlive() {
        #expect(ChatSetup.keyMissing.isBusy && !ChatSetup.keyMissing.waits)
        #expect(ChatSetup.publishing.isBusy && ChatSetup.waitingForKey.isBusy)
        #expect(!ChatSetup.tooManyDevices.isBusy)
        // The tightened line (key-recovery-design §0.1): what stays, who is signed out, what friends see.
        #expect(MessagesWording.startFreshWarning(isPad: false)
            == "Earlier messages stay on your other devices, which are signed out. Friends see a new key.")
        #expect(MessagesWording.startFreshTitle(isPad: true) == "Start fresh on this iPad?")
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
