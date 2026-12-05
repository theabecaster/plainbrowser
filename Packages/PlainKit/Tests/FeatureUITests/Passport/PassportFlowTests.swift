import BrowserCore
import Foundation
import Messages
import Testing
@testable import FeatureUI

/// A scripted system sheet.
@MainActor
final class ScriptedAuthorizer: PassportAuthorizing {
    var appleCancels = false
    var passkeyExistsLocally = false
    var name: (String?, String?) = ("Abraham", "Gonzalez")
    private(set) var log: [String] = []

    func apple(nonce: String) async throws -> AppleCredential {
        log.append("apple")
        if appleCancels { throw PassportFailure.cancelled }
        return AppleCredential(identityToken: "token", authorizationCode: "code", nonce: nonce, givenName: name.0, familyName: name.1)
    }

    func passkeyAssertion(_ challenge: PasskeyChallenge, onlyLocal: Bool) async throws -> PasskeyAssertion {
        log.append("assert:\(onlyLocal ? "local" : "any")")
        guard passkeyExistsLocally || !onlyLocal else { throw PassportFailure.cancelled }
        return PasskeyAssertion(
            challengeID: challenge.challengeID, credentialID: Data([1]), clientDataJSON: Data(), authenticatorData: Data(),
            signature: Data(), userHandle: nil
        )
    }

    func passkeyRegistration(_ challenge: PasskeyRegistrationChallenge) async throws -> PasskeyRegistration {
        log.append("register")
        return PasskeyRegistration(challengeID: challenge.challengeID, credentialID: Data([2]), clientDataJSON: Data(), attestationObject: Data())
    }

    func passkeyRenamed(relyingParty: String, userID: Data, handle: String) { log.append("renamed:\(handle)") }
    func passkeyUnknown(relyingParty: String, credentialID: Data) { log.append("unknown") }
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
        PassportFlow(service: service, authorizer: authorizer, environment: .dev, music: music, isOnline: { true })
    }

    private func settle(_ condition: @MainActor () -> Bool) async {
        for _ in 0..<400 where !condition() { try? await Task.sleep(for: .milliseconds(5)) }
    }

    @Test func newAccountWithApple_inviteThenHandleThenPrint() async {
        let flow = flow()
        #expect(flow.stage == .offer)
        #expect(flow.offerLine == "For friends who use Plain.")
        await flow.continueWithApple()
        // The gate is on: one Apple sheet, then the invite field.
        #expect(flow.stage == .invite)
        #expect(flow.failure == nil)
        flow.setInviteText("wrong-code-00")
        #expect(!flow.canSubmitInvite)
        flow.setInviteText("0000-0000-0000")
        await flow.submitInvite()
        #expect(flow.stage == .invite)
        #expect(flow.failure == .inviteInvalid)
        // Typing clears the line.
        flow.setInviteText("passpart2026")
        #expect(flow.failure == nil)
        #expect(flow.inviteText == "PASS-PART-2026")
        await flow.submitInvite()
        #expect(flow.stage == .handle)
        // The Apple name seeds the handle and is never sent.
        #expect(flow.handleText == "abraham")
        await settle { flow.handleStatus == .available }
        #expect(flow.handleStatus == .available)
        var signedUp: String?? = nil
        flow.onSignedUp = { signedUp = .some($0) }
        await flow.setHandle()
        #expect(flow.stage == .print)
        flow.stamped()
        flow.finishPrint()
        #expect(flow.stage == .home)
        #expect(signedUp == .some(nil))
        #expect(music.cues == ["offer", "handle", "print", "stamp", "resolve"])
        #expect(authorizer.log == ["apple"])
        #expect(service.calls.filter { $0.hasPrefix("signInWithApple") } == ["signInWithApple:-", "signInWithApple:000000000000", "signInWithApple:PASSPART2026"])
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
        let offline = PassportFlow(service: service, authorizer: authorizer, environment: .dev, isOnline: { false })
        service.script.nextFailure = .offline
        await offline.continueWithApple()
        #expect(offline.failure == .offline)
        #expect(offline.failure?.line == "You're offline.")
        let online = flow()
        service.script.nextFailure = .offline
        await online.continueWithApple()
        #expect(online.failure?.line == "Messages can't be reached right now.")
        service.script.nextFailure = .server(code: "apple_token")
        await online.continueWithApple()
        #expect(online.failure?.line == "Couldn't sign in.")
        service.script.nextFailure = .rateLimited(retryAfter: 30)
        await online.continueWithApple()
        #expect(online.failure?.line == "Try again later.")
    }

    @Test func pendingInviteNamesTheInviterAndGoesWithTheSignUp() async {
        let flow = flow()
        flow.receiveInvite("pass-part-2026")
        await settle { flow.inviteLine != nil }
        #expect(flow.offerLine == "@ana invited you.")
        var inviter: String?
        flow.onSignedUp = { inviter = $0 }
        await flow.continueWithApple()
        // No invite field: the tap on the sign-in button was the consent.
        #expect(flow.stage == .handle)
        flow.setHandleText("Abe G")
        #expect(flow.handleText == "abeg")
        await settle { flow.handleStatus == .available }
        await flow.setHandle()
        flow.finishPrint()
        #expect(inviter == "ana")
    }

    @Test func aDeadPendingInviteStaysInTheField() async {
        service.script.inviteCode = "ZZZZZZZZZZZZ"
        let flow = flow()
        flow.receiveInvite("PASSPART2026")
        await flow.continueWithApple()
        #expect(flow.stage == .invite)
        #expect(flow.failure == .inviteInvalid)
        #expect(flow.inviteText == "PASS-PART-2026")
        flow.cancelInvite()
        #expect(flow.stage == .offer)
    }

    @Test func handleFieldStates() async {
        service.script.inviteCode = nil
        authorizer.name = (nil, nil)
        let flow = flow()
        await flow.continueWithApple()
        #expect(flow.stage == .handle)
        #expect(flow.handleStatus == .empty)
        flow.setHandleText("ab")
        #expect(flow.handleStatus == .problem(.tooShort))
        #expect(flow.handleStatus.line == nil)
        #expect(!flow.handleStatus.isUnavailable)
        flow.setHandleText("ab-c")
        #expect(flow.handleStatus.line == "Letters, numbers, . and _ only.")
        flow.setHandleText("ana")
        #expect(flow.handleStatus == .checking)
        await settle { flow.handleStatus != .checking }
        #expect(flow.handleStatus == .problem(.unavailable))
        #expect(flow.handleStatus.line == "Handle unavailable")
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

    @Test func aHandleLostToARaceTurnsTheFieldRed() async {
        service.script.inviteCode = nil
        let flow = flow()
        await flow.continueWithApple()
        flow.setHandleText("zoe")
        await settle { flow.handleStatus == .available }
        service.script.takenHandles.insert("zoe")
        await flow.setHandle()
        #expect(flow.stage == .handle)
        #expect(flow.handleStatus == .problem(.unavailable))
    }

    @Test func passkey_noneHereAsksBeforeCreating() async {
        let flow = flow()
        await flow.usePasskey()
        #expect(flow.asksAboutPasskey)
        #expect(flow.stage == .offer)
        flow.asksAboutPasskey = false
        // Create Passkey: the code comes before the passkey exists.
        await flow.createPasskey()
        #expect(flow.stage == .invite)
        #expect(!authorizer.log.contains("register"))
        flow.setInviteText("PASSPART2026")
        await flow.submitInvite()
        #expect(flow.stage == .handle)
        flow.setHandleText("abe")
        await settle { flow.handleStatus == .available }
        await flow.setHandle()
        #expect(authorizer.log == ["assert:local", "register", "renamed:@abe"])
    }

    @Test func passkey_unknownIsReportedAndRefused() async {
        authorizer.passkeyExistsLocally = true
        let flow = flow()
        await flow.usePasskey()
        #expect(flow.failure == .signIn)
        #expect(authorizer.log == ["assert:local", "unknown"])
    }

    @Test func passkey_signsInAnExistingAccount() async {
        authorizer.passkeyExistsLocally = true
        service.script.passkeyExists = true
        let flow = flow()
        await flow.usePasskey()
        #expect(flow.stage == .home)
    }

    @Test func registrationRefusals() {
        #expect(PassportFlow.refusesRegistration(.inviteInvalid))
        #expect(PassportFlow.refusesRegistration(.server(code: "passkey_origin")))
        #expect(!PassportFlow.refusesRegistration(.offline))
        #expect(!PassportFlow.refusesRegistration(.rateLimited(retryAfter: 1)))
        #expect(!PassportFlow.refusesRegistration(.server(code: "passkey_exists")))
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
        for _ in 0..<400 where !condition() { try? await Task.sleep(for: .milliseconds(5)) }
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

    @Test func noScanRowWithoutACodeOnScreen() async throws {
        let home = home()
        home.codeAppeared()
        await settle { home.code != nil }
        home.codeDisappeared()
        service.simulateScan()
        try await Task.sleep(for: .milliseconds(40))
        #expect(home.scan == nil)
    }

    @Test func inviteRowStates() async {
        let home = home()
        #expect(home.inviteValue == nil)
        #expect(home.inviteEnabled)
        await home.loadAllowance()
        #expect(home.inviteValue == "2 left")
        let now = PassportFixtureService.created
        service.script.allowance = InviteAllowance(validCount: 3, canMint: false, nextAt: now.addingTimeInterval(8 * 24 * 3600), reason: .limit)
        await home.loadAllowance()
        #expect(home.inviteValue == "None left")
        #expect(!home.inviteEnabled)
        #expect(home.inviteFooter(now: now)?.hasPrefix("You can invite again on ") == true)
        service.script.allowance = InviteAllowance(validCount: 0, canMint: false, nextAt: now.addingTimeInterval(6 * 24 * 3600), reason: .new)
        await home.loadAllowance()
        #expect(home.inviteFooter(now: now)?.hasPrefix("You can invite friends from ") == true)
        service.script.allowance = InviteAllowance(validCount: 0, canMint: false, reason: .hold)
        await home.loadAllowance()
        #expect(home.inviteFooter(now: now) == "You can't invite friends right now.")
    }

    @Test func mintOnce_reuseUntilShared() async throws {
        let home = home()
        let first = try #require(await home.invite())
        #expect(first.link.absoluteString == "https://dev.plainbrowser.com/join#\(first.invite.code)")
        #expect(home.inviteValue == "1 ready")
        // Cancelling the sheet costs nothing: the same code is shared again.
        await home.inviteSheetClosed(first.invite, completed: false)
        let again = try #require(await home.invite())
        #expect(again.invite == first.invite)
        await home.inviteSheetClosed(first.invite, completed: true)
        let next = try #require(await home.invite())
        #expect(next.invite != first.invite)
        #expect(service.calls.filter { $0 == "mintInvite" }.count == 2)
    }

    @Test func mintFailureSaysWhy() async {
        let home = home()
        service.script.nextFailure = .offline
        #expect(await home.invite() == nil)
        #expect(home.inviteFooter() == "Messages can't be reached right now.")
        #expect(!home.isMinting)
    }

    @Test func signOutNamesTheLoss() async {
        let home = home()
        #expect(home.signOutMessage(device: "iPhone") == "Messages on this iPhone are deleted.")
        service.unsentCount = 2
        #expect(home.signOutMessage(device: "iPad") == "Messages on this iPad are deleted. 2 unsent messages are deleted.")
        service.unsentCount = 1
        #expect(home.signOutMessage(device: "iPhone").hasSuffix("1 unsent message is deleted."))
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
        let request = home.incomingRequests[0]
        await home.accept(request)
        #expect(home.incomingRequests.isEmpty)
    }
}

@MainActor
@Suite struct PassportFoundTests {
    let service = PassportFixtureService.signedIn()
    let k = PassportFixtureService.fingerprint

    private func found(_ handle: String, _ source: PassportFoundModel.Source, k: String? = PassportFixtureService.fingerprint) -> PassportFoundModel {
        PassportFoundModel(code: PassportCode(handle: handle, k: k), source: source, service: service, isOnline: { true })
    }

    @Test func aScanShowsTheSeal_aLinkNever() async {
        let scan = found("ben", .scan)
        await scan.check()
        #expect(scan.isVerified)
        #expect(scan.actionTitle == "Add")
        #expect(scan.title == "Add a Friend")
        #expect(scan.line == nil)
        let link = found("ben", .link)
        await link.check()
        #expect(!link.isVerified)
        #expect(link.actionTitle == "Add")
        let bare = found("ben", .scan, k: nil)
        await bare.check()
        #expect(!bare.isVerified)
    }

    @Test func everyVerdictHasItsWordsAndAction() async {
        let cases: [(String, String, String?, String?)] = [
            ("ana", "@ana", "Message", nil),
            ("mia", "Identity Changed", "Accept", "Mia's identity changed."),
            ("sam", "@sam", "Message", "Sam's devices changed."),
            ("eve", "Add a Friend", nil, "This code doesn't match @eve."),
            ("newbie", "Add a Friend", nil, "@newbie can't get messages yet."),
            ("max", "Add a Friend", "Unblock", "You blocked @max."),
            ("ghost", "Add a Friend", nil, "This code no longer works."),
        ]
        for (handle, title, action, line) in cases {
            let model = found(handle, .scan)
            await model.check()
            #expect(model.title == title, "\(handle)")
            #expect(model.actionTitle == action, "\(handle)")
            #expect(model.line == line, "\(handle)")
        }
    }

    @Test func aTypedHandleNobodyHasOffersAnInvite() async {
        let model = found("ghost", .search, k: nil)
        await model.check()
        #expect(model.line == "No one has that handle.")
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
        #expect(limited.line == "Too many lookups. Try again in a few minutes.")
        #expect(!limited.canRetry)
    }

    @Test func addSendsTheNumberOnlyFromAScan() async {
        let scan = found("ben", .scan)
        await scan.check()
        #expect(await scan.act(n: "nnn") == "conversation-ben")
        let link = found("leo", .link)
        await link.check()
        #expect(await link.act(n: "nnn") == "conversation-leo")
        #expect(service.calls.filter { $0.hasPrefix("add") } == ["add:ben:n", "add:leo:-"])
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
        PassportFlow(service: service, authorizer: authorizer, environment: .dev, isOnline: { true })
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

    @Test func aNewerInviteSurvivesAnOlderAttempt() async {
        service.script.delay = .milliseconds(40)
        service.script.inviteCode = "PASSPART2026"
        let flow = flow()
        flow.receiveInvite("PASSPART2026")
        async let signIn: Void = flow.continueWithApple()
        try? await Task.sleep(for: .milliseconds(10))
        // A second link arrives while the first attempt is on its way.
        flow.receiveInvite("7KQ2M9XB4T01")
        await signIn
        #expect(flow.stage == .handle)
        // The attempt spent the code it started with; the newer one is still there.
        #expect(service.calls.contains("signInWithApple:PASSPART2026"))
        service.script.delay = .zero
        await service.signOut()
        await settle { flow.stage == .offer }
        service.script.inviteCode = "7KQ2M9XB4T01"
        await flow.continueWithApple()
        #expect(service.calls.contains("signInWithApple:7KQ2M9XB4T01"))
    }

    @Test func aPrintDoesNotOutliveItsSession() async {
        service.script.inviteCode = nil
        let flow = flow()
        await flow.continueWithApple()
        flow.setHandleText("zoe")
        await settle { flow.handleStatus == .available }
        await flow.setHandle()
        #expect(flow.stage == .print)
        // The session ends mid-print; an existing account then signs in.
        await service.signOut()
        await settle { flow.stage == .offer }
        service.script.existingHandle = "abe"
        var signedUp = false
        flow.onSignedUp = { _ in signedUp = true }
        await flow.continueWithApple()
        #expect(flow.stage == .home)
        flow.finishPrint()
        #expect(!signedUp)
    }

    @Test func foundCardClosedMeansNoConversation() async {
        let signedIn = PassportFixtureService.signedIn()
        let model = PassportFoundModel(code: PassportCode(handle: "ben"), source: .link, service: signedIn, isOnline: { true })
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
