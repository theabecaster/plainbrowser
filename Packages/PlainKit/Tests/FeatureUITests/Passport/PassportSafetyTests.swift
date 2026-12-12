#if os(iOS)
import BrowserCore
import Foundation
import Messages
import Testing
@testable import FeatureUI

/// Messages' safety on the Passport (review package 4): the ban notice's way out, requests'
/// progress and wording, and the rows that open the screen they name.
@MainActor
@Suite struct PassportSafetyTests {
    private func make(_ service: PassportFixtureService, environment: PassportEnvironment = .prod) -> PassportCoordinator {
        PassportCoordinator(service: service, authorizer: ScriptedAuthorizer(), environment: environment)
    }

    // MARK: The ban (M16)

    /// A banned account's Passport is the notice, and Delete Account works from it: a fresh
    /// sign-in first, then the account is gone.
    @Test func aBannedAccountCanStillDeleteAndSignOut() async {
        let service = PassportFixtureService.banned(rule: 6)
        let coordinator = make(service)
        #expect(coordinator.flow.isBanned)
        if case .stopped = coordinator.flow.stage {} else { Issue.record("stage \(coordinator.flow.stage)") }
        #expect(service.bannedRule == 6)
        await coordinator.home.deleteAccount()
        #expect(service.calls.contains("reauthApple"))
        #expect(service.account == .signedOut)
        #expect(coordinator.home.leaveLine == nil)

        let other = PassportFixtureService.banned()
        await make(other).home.signOut()
        #expect(other.account == .signedOut)
    }

    /// The account push opens Notices over whatever the Passport presented (My Code, the
    /// scanner): nothing stays over it (review 125-2).
    @Test func notificationsOpenNoticesOverEverythingThePassportPresents() {
        let coordinator = make(PassportFixtureService.banned(rule: 6))
        coordinator.notices = NoticesCenter(client: NoticesClient(transport: NoticesFixtureServer(now: { Date() })))
        coordinator.showsMyCode = true
        coordinator.showsScanner = true
        coordinator.open(.notices)
        #expect(coordinator.path == [.notices])
        #expect(!coordinator.showsMyCode && !coordinator.showsScanner && coordinator.found == nil && coordinator.entry == nil)
    }

    /// The account push opens Notices over the device-joining code, approval sheet, and any
    /// pending join transition (review 133-4).
    @Test func notificationsOpenNoticesOverJoinSheets() {
        let coordinator = make(PassportFixtureService.signedIn())
        coordinator.notices = NoticesCenter(client: NoticesClient(transport: NoticesFixtureServer(now: { Date() })))
        coordinator.showsJoinCode = true
        coordinator.joinAllow = JoinAllowSheet(phase: .checking("join-code"))
        coordinator.open(.notices)
        #expect(coordinator.path == [.notices])
        #expect(!coordinator.showsJoinCode)
        #expect(coordinator.joinAllow == nil)

        // A pending scanned join code cannot reopen the approval sheet after Notices opens.
        coordinator.scannedJoin("join-code")
        coordinator.open(.notices)
        coordinator.scannerDismissed()
        #expect(coordinator.path == [.notices])
        #expect(coordinator.joinAllow == nil)

        // A pending Scan Again cannot reopen the scanner after Notices opens.
        coordinator.joinAllow = JoinAllowSheet(phase: .checking("join-code"))
        coordinator.scanAgain()
        coordinator.open(.notices)
        coordinator.joinAllowDismissed()
        #expect(coordinator.path == [.notices])
        #expect(!coordinator.showsScanner)
    }

    /// The support link is the build's own server's: Plain Dev's never points at production.
    @Test func theSupportLinkFollowsTheBuildsServer() {
        #expect(PassportEnvironment.dev.supportURL.absoluteString == "https://dev.plainbrowser.com/support")
        #expect(PassportEnvironment.prod.supportURL.absoluteString == "https://plainbrowser.com/support")
    }

    /// Guidelines 1.2 and 5.1.1(i) (docs/app-store-readiness.md): the line under the sign-in
    /// buttons agrees to the terms, and both its names open the documents on the build's own host;
    /// About links the same documents and the support page.
    @Test func signingUpAgreesToTermsThatAreOneTapAway() throws {
        for environment in [PassportEnvironment.dev, .prod] {
            let line = PassportTermsLine.text(environment)
            #expect(String(line.characters) == "By continuing, you agree to the Terms of Use and Privacy Policy.")
            let links = line.runs.compactMap(\.link)
            #expect(links == [environment.termsURL, environment.privacyPolicyURL])
            let about = AboutInfo(name: "Plain", version: "1", build: "1", environment: environment, documents: [])
            #expect([about.privacyPolicyURL, about.termsURL, about.supportURL]
                == [environment.privacyPolicyURL, environment.termsURL, environment.supportURL])
        }
        #expect(PassportEnvironment.prod.termsURL.absoluteString == "https://plainbrowser.com/terms")
        #expect(PassportEnvironment.prod.privacyPolicyURL.absoluteString == "https://plainbrowser.com/privacy")
        #expect(PassportEnvironment.dev.termsURL.absoluteString == "https://dev.plainbrowser.com/terms")
    }

    // MARK: Requests (M17, M28)

    /// While Accept runs, the request shows it and a second tap (Accept or Delete) does nothing.
    @Test func aRequestAnswersOneAtATimeWithProgress() async throws {
        let service = PassportFixtureService.signedIn()
        service.script.delay = .milliseconds(300)
        let home = make(service).home
        let request = try #require(home.incomingRequests.first)
        let accepting = Task { await home.accept(request) }
        for _ in 0..<100 where home.requestWork[request.id] == nil { try await Task.sleep(for: .milliseconds(5)) }
        #expect(home.requestWork[request.id] == .accept)
        #expect(await home.delete(request) == false)
        #expect(await accepting.value)
        #expect(home.requestWork[request.id] == nil)
        #expect(service.calls.filter { $0.hasPrefix("accept:") || $0.hasPrefix("delete:") } == ["accept:\(request.id)"])
    }

    /// A failure is one line under that request, never only a vibration; the next try clears it.
    @Test func aFailedAnswerSaysSoInOneLine() async throws {
        let service = PassportFixtureService.signedIn()
        let home = make(service).home
        let request = try #require(home.incomingRequests.first)
        service.script.nextFailure = .server(code: "boom")
        #expect(await home.accept(request) == false)
        #expect(home.requestFailures[request.id] == "Couldn't accept. Try again.")
        service.script.nextFailure = .server(code: "boom")
        #expect(await home.delete(request) == false)
        #expect(home.requestFailures[request.id] == "Couldn't delete. Try again.")
        service.script.nextFailure = .rateLimited(retryAfter: 60)
        #expect(await home.delete(request) == false)
        #expect(home.requestFailures[request.id] == PassportFailure.rateLimited(retryAfter: 60).line)
        #expect(await home.delete(request))
        #expect(home.requestFailures[request.id] == nil)
    }

    /// A group invite reads as who invited you, and to what (add-friends-redesign §3.1).
    @Test func aGroupInviteNamesWhoInvitedYou() {
        #expect(AddFriendsWording.invited("Sam", to: "Climbing") == "Sam invited you to Climbing")
        #expect(AddFriendsWording.invited("leo", to: nil) == "leo invited you to a group")
        #expect(AddFriendsWording.invited("leo", to: "") == "leo invited you to a group")
    }

    // MARK: Routes (M27)

    /// Messages' controls open Add Friends as the sheet's first screen, a typed username looked
    /// up; signed out, the sign-up comes first and nothing opens yet.
    @Test func messagesControlsOpenAddFriends() {
        let signedIn = make(PassportFixtureService.signedIn())
        signedIn.open(.addFriends)
        #expect(signedIn.root == .addFriends)
        #expect(signedIn.path.isEmpty)
        signedIn.open(.find("Ben"))
        #expect(signedIn.addFriends.query == "ben")
        let signedOut = make(PassportFixtureService())
        signedOut.open(.addFriends)
        #expect(signedOut.root == .home)
    }
}
#endif
