#if os(iOS)
import BrowserCore
import Foundation
import Messages
import Testing
import UIKit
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

    /// In Spanish the documents open their Spanish courtesy translation (the English governs);
    /// a language without one opens the English.
    @Test func legalPagesOpenInTheAppsLanguageWhenTranslated() {
        #expect(FixedChoices.privacyPolicyURL(webHost: "plainbrowser.com", language: "es").absoluteString
            == "https://plainbrowser.com/privacy?lang=es")
        #expect(FixedChoices.termsURL(webHost: "plainbrowser.com", language: "es-419").absoluteString
            == "https://plainbrowser.com/terms?lang=es")
        #expect(FixedChoices.termsURL(webHost: "plainbrowser.com", language: "en").absoluteString
            == "https://plainbrowser.com/terms")
        #expect(FixedChoices.privacyPolicyURL(webHost: "plainbrowser.com", language: "fr").absoluteString
            == "https://plainbrowser.com/privacy")
        #expect(FixedChoices.privacyPolicyURL(webHost: "plainbrowser.com", language: nil).absoluteString
            == "https://plainbrowser.com/privacy")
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

    /// When a Passport is already presented in another or inactive scene, presenting a route
    /// (`.notices` from an account push or a toast's Show) dismisses the old presentation without
    /// animation and presents fresh in the requesting front scene; same-scene active reuse and
    /// explicit dismiss stay intact (reviews 134-4, 135-4).
    @Test func routesLandInTheFrontScene() throws {
        struct Event: Equatable {
            var action: String
            var presenter: ObjectIdentifier
            var animated: Bool
        }
        @MainActor final class Harness {
            let sceneA = UIViewController()
            let sceneB = UIViewController()
            let sceneAToken = NSObject()
            let sceneBToken = NSObject()
            var activeA = true
            let activeB = true
            var front: UIViewController
            var presentedBy: [ObjectIdentifier: UIViewController] = [:]
            var presentedIn: [ObjectIdentifier: UIViewController] = [:]
            var events: [Event] = []

            init() { front = sceneA }
        }

        let host = PassportHost()
        let service = PassportFixtureService.signedIn()
        host.notices = NoticesCenter(client: NoticesClient(transport: NoticesFixtureServer(now: { Date() })))
        let harness = Harness()

        host.install(service: service, authorizer: ScriptedAuthorizer()) { harness.front }
        host.scenePlacement = { controller in
            let owner = harness.presentedBy[ObjectIdentifier(controller)] ?? controller
            if owner === harness.sceneA { return .init(id: ObjectIdentifier(harness.sceneAToken), isActive: harness.activeA) }
            if owner === harness.sceneB { return .init(id: ObjectIdentifier(harness.sceneBToken), isActive: harness.activeB) }
            return nil
        }
        host.presenterOf = { sheet in harness.presentedBy[ObjectIdentifier(sheet)] }
        host.presentSheet = { presenter, sheet, animated, completion in
            harness.presentedBy[ObjectIdentifier(sheet)] = presenter
            harness.presentedIn[ObjectIdentifier(presenter)] = sheet
            harness.events.append(Event(action: "present", presenter: ObjectIdentifier(presenter), animated: animated))
            completion?()
        }
        host.dismissSheet = { presenter, animated, completion in
            harness.events.append(Event(action: "dismiss", presenter: ObjectIdentifier(presenter), animated: animated))
            if let sheet = harness.presentedIn.removeValue(forKey: ObjectIdentifier(presenter)) {
                harness.presentedBy.removeValue(forKey: ObjectIdentifier(sheet))
            }
            completion?()
        }

        // First presentation in active scene A.
        let first = try #require(host.present())
        #expect(harness.events == [Event(action: "present", presenter: ObjectIdentifier(harness.sceneA), animated: true)])

        // Same active scene A reuses the existing coordinator in place.
        let reused = try #require(host.present(route: .notices))
        #expect(reused === first)
        #expect(reused.path == [.notices])
        #expect(harness.events.count == 1, "same active scene reuses without dismissing")

        // Push arrives while scene B is the front scene: scene A is dismissed without animation
        // and Notices opens fresh in scene B.
        harness.front = harness.sceneB
        harness.activeA = false
        let movedToB = try #require(host.present(route: .notices))
        #expect(movedToB !== first)
        #expect(movedToB.path == [.notices])
        #expect(Array(harness.events.suffix(2)) == [
            Event(action: "dismiss", presenter: ObjectIdentifier(harness.sceneA), animated: false),
            Event(action: "present", presenter: ObjectIdentifier(harness.sceneB), animated: true),
        ])

        // Toast Show in Split View (both scenes active, explicit `from: sceneA`): dismisses
        // scene B without animation and opens Notices in scene A.
        harness.activeA = true
        let backToA = try #require(host.present(route: .notices, from: harness.sceneA))
        #expect(backToA !== movedToB)
        #expect(backToA.path == [.notices])
        #expect(Array(harness.events.suffix(2)) == [
            Event(action: "dismiss", presenter: ObjectIdentifier(harness.sceneB), animated: false),
            Event(action: "present", presenter: ObjectIdentifier(harness.sceneA), animated: true),
        ])

        // Existing presentation in an inactive scene is replaced even for the same scene.
        harness.front = harness.sceneA
        harness.activeA = false
        let replacedInactive = try #require(host.present(route: .notices))
        #expect(replacedInactive !== backToA)
        #expect(replacedInactive.path == [.notices])
        #expect(Array(harness.events.suffix(2)) == [
            Event(action: "dismiss", presenter: ObjectIdentifier(harness.sceneA), animated: false),
            Event(action: "present", presenter: ObjectIdentifier(harness.sceneA), animated: true),
        ])

        // Explicit dismiss stays intact.
        host.dismiss()
        #expect(harness.events.last == Event(action: "dismiss", presenter: ObjectIdentifier(harness.sceneA), animated: true))
        #expect(harness.presentedIn.isEmpty)
    }

    /// Covers `PassportHost` forwarding the view controller it shows the Passport over (not
    /// whichever window is now in front) to `prepareOpenConversation`; the app's lookup of that
    /// window's browser lives in `Plain/AppMessages.swift` (`browser(for:)`, shared with Notices
    /// links).
    @Test func openingConversationPassesPresentingController() throws {
        @MainActor final class Harness {
            let sceneA = UIViewController()
            let sceneB = UIViewController()
            var front: UIViewController
            var presentedBy: [ObjectIdentifier: UIViewController] = [:]
            var captured: [UIViewController?] = []
            var delivered: [String] = []

            init() { front = sceneA }
        }

        let host = PassportHost()
        let harness = Harness()
        host.install(service: PassportFixtureService.signedIn(), authorizer: ScriptedAuthorizer()) { harness.front }
        host.presenterOf = { harness.presentedBy[ObjectIdentifier($0)] }
        host.presentSheet = { presenter, sheet, _, completion in
            harness.presentedBy[ObjectIdentifier(sheet)] = presenter
            completion?()
        }
        host.dismissSheet = { _, _, completion in completion?() }
        host.prepareOpenConversation = { presenter in
            harness.captured.append(presenter)
            return { id in harness.delivered.append(id) }
        }

        let coordinator = try #require(host.present())
        // Window B moves in front while window A's Passport is still shown.
        harness.front = harness.sceneB

        let deliver = try #require(coordinator.prepareOpenConversation?())
        #expect(harness.captured.count == 1)
        #expect(harness.captured[0] === harness.sceneA)
        deliver("conversation-1")
        #expect(harness.delivered == ["conversation-1"])

        coordinator.onOpenConversation?("conversation-2")
        #expect(harness.captured.count == 2)
        #expect(harness.captured[1] === harness.sceneA)
        #expect(harness.delivered == ["conversation-1", "conversation-2"])
    }
}
#endif
