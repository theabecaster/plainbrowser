#if os(iOS)
import BrowserCore
import Foundation
import Messages
import Testing
@testable import FeatureUI

/// A scripted Turn On card: whether it offers, and the answers it got.
@MainActor
final class ScriptedNotificationsAsk: PassportNotificationsAsking {
    var offers = true
    private(set) var turnOns = 0
    private(set) var notNows = 0
    private(set) var refreshes = 0

    var hasStatus = true
    var offersStep: Bool { offers }
    func refresh() async {
        refreshes += 1
        hasStatus = true
    }
    func turnOn() async {
        turnOns += 1
        offers = false
    }
    func notNow() {
        notNows += 1
        offers = false
    }
}

/// iOS's side, scripted: its answer and how often it asked.
@MainActor
final class ScriptedIOS {
    var status = PassportNotifications.State.notAsked
    var asked = 0

    /// A live asking on this script and `defaults`; iOS's answer to its question is `answer`.
    func ask(defaults: UserDefaults, answer: PassportNotifications.State = .off) -> PassportNotificationsAsk {
        PassportNotificationsAsk(defaults: defaults, read: { [self] in status }, ask: { [self] in
            asked += 1
            status = answer
        })
    }
}

/// When Messages asks for notifications (docs/research/notification-permission.md).
@MainActor
@Suite struct PassportNotificationsAskTests {
    let service = PassportFixtureService()
    let authorizer = ScriptedAuthorizer()
    let ask = ScriptedNotificationsAsk()

    private func flow() -> PassportFlow {
        PassportFlow(service: service, authorizer: authorizer, environment: .dev, isOnline: { true }, defaults: .passportTest(), notifications: ask)
    }

    private func settle(_ condition: @MainActor () -> Bool) async {
        for _ in 0..<400 where !condition() { try? await Task.sleep(for: .milliseconds(5)) }
    }

    /// Through the profile to the print, with the card's decision still to come.
    private func signUp(_ flow: PassportFlow) async {
        await flow.continueWithApple()
        await settle { flow.handleStatus == .available }
        await flow.setHandle()
        #expect(flow.stage == .print)
    }

    // MARK: The rules

    @Test func stepOnlyWhileIOSHasNeverAskedAndOnce() {
        #expect(PassportNotificationsRules(status: .notAsked).offersStep)
        // Not read yet: nothing is guessed.
        #expect(!PassportNotificationsRules(status: nil).offersStep)
        for answered in [PassportNotifications.State.on, .quiet, .off] {
            #expect(!PassportNotificationsRules(status: answered).offersStep)
        }
        // Turn On or Not Now once: never again on this device.
        #expect(!PassportNotificationsRules(status: .notAsked, stepAnswers: 1).offersStep)
    }

    @Test func lineIsTheSecondChanceOnce() {
        // After Not Now on the card, or with no card ever (an account from before it).
        #expect(PassportNotificationsRules(status: .notAsked, stepAnswers: 1).offersLine)
        #expect(PassportNotificationsRules(status: .notAsked).offersLine)
        #expect(!PassportNotificationsRules(status: .notAsked, lineShows: 1).offersLine)
        // A no in iOS's prompt ends every offer; allowed needs none.
        #expect(!PassportNotificationsRules(status: .off).offersLine)
        #expect(!PassportNotificationsRules(status: .on).offersLine)
        #expect(!PassportNotificationsRules(status: .quiet).offersLine)
        #expect(!PassportNotificationsRules(status: nil).offersLine)
    }

    @Test func neverProvisional() {
        // Quiet delivery would hide a friend's message: full alerts only.
        #expect(FixedChoices.notificationsProvisional == false)
    }

    // MARK: The device's counts

    @Test func liveAskCountsAnswersOnThisDevice() async {
        let defaults = UserDefaults.passportTest()
        let ios = ScriptedIOS()
        let live = ios.ask(defaults: defaults)
        #expect(!live.offersStep)
        await live.refresh()
        #expect(live.offersStep)
        live.notNow()
        #expect(!live.offersStep)
        #expect(ios.asked == 0)
        // Not Now leaves the second chance, once.
        #expect(live.takeLine())
        #expect(!live.takeLine())
        // Another launch on the same device remembers both.
        let later = ios.ask(defaults: defaults)
        await later.refresh()
        #expect(!later.offersStep && !later.rules.offersLine)
    }

    @Test func turnOnAsksIOSOnceAndReadsTheAnswer() async {
        let ios = ScriptedIOS()
        let live = ios.ask(defaults: .passportTest())
        await live.refresh()
        await live.turnOn()
        #expect(ios.asked == 1)
        #expect(live.status == .off)
        // A no: no card, no line.
        #expect(!live.offersStep)
        #expect(!live.takeLine())
    }

    // MARK: The flow

    @Test func cardFollowsThePrintThenSignUpEnds() async {
        let flow = flow()
        var signedUp = 0
        flow.onSignedUp = { signedUp += 1 }
        await signUp(flow)
        flow.finishPrint()
        #expect(flow.stage == .notifications)
        #expect(flow.formPhase == .other)
        #expect(signedUp == 0)
        await flow.turnOnNotifications()
        #expect(ask.turnOns == 1 && ask.notNows == 0)
        #expect(flow.stage == .home)
        #expect(signedUp == 1)
        // A second tap after the card left does nothing.
        await flow.turnOnNotifications()
        flow.notificationsNotNow()
        #expect(ask.turnOns == 1 && ask.notNows == 0 && signedUp == 1)
    }

    @Test func notNowIsAnAnswerAndTheFlowGoesOn() async {
        let flow = flow()
        var signedUp = false
        flow.onSignedUp = { signedUp = true }
        await signUp(flow)
        flow.finishPrint()
        flow.notificationsNotNow()
        #expect(ask.notNows == 1 && ask.turnOns == 0)
        #expect(flow.stage == .home && signedUp)
    }

    @Test func noCardWhenNotOffered() async {
        ask.offers = false
        let flow = flow()
        var signedUp = false
        flow.onSignedUp = { signedUp = true }
        await signUp(flow)
        flow.finishPrint()
        #expect(flow.stage == .home && signedUp)
    }

    /// A sign-in makes Messages real on this device too: the card comes before the host takes over.
    @Test func cardFollowsAnExistingAccountsSignIn() async {
        service.script.existingHandle = "abe"
        let flow = flow()
        var signedIn = 0
        flow.onSignedIn = { signedIn += 1 }
        await flow.continueWithApple()
        await settle { flow.stage == .notifications }
        #expect(flow.stage == .notifications)
        #expect(signedIn == 0)
        flow.notificationsNotNow()
        #expect(flow.stage == .home)
        #expect(signedIn == 1)
    }

    /// The sheet closed on the card: nothing is counted, and the flow does not stay on it.
    @Test func closingOnTheCardCountsNothing() async {
        let flow = flow()
        var signedUp = false
        flow.onSignedUp = { signedUp = true }
        await signUp(flow)
        flow.finishPrint()
        #expect(flow.stage == .notifications)
        flow.closing()
        #expect(flow.stage == .home)
        #expect(ask.turnOns == 0 && ask.notNows == 0)
        #expect(!signedUp)
    }

    /// iOS's answer still out when the print ends (review): read first, then the card.
    @Test func unreadStatusIsReadBeforeDeciding() async {
        let flow = flow()
        var signedUp = false
        flow.onSignedUp = { signedUp = true }
        await signUp(flow)
        ask.hasStatus = false
        flow.finishPrint()
        await settle { flow.stage == .notifications }
        #expect(flow.stage == .notifications)
        #expect(!signedUp)
    }

    @Test func theFlowReadsIOSAsItOpens() async {
        _ = flow()
        await settle { ask.refreshes > 0 }
        #expect(ask.refreshes == 1)
    }

    // MARK: Words

    @Test func lineNamesThePerson() {
        #expect(ComposerNotificationsLine.line(name: "Ana") == "Know when Ana replies.")
        #expect(ComposerNotificationsLine.line(name: nil) == "Know when the group replies.")
        #expect(PassportNotifications.rowValue(.off) == "Off")
        #expect(PassportNotifications.rowValue(.notAsked) == "Not set up")
    }

    /// The system is read only in an app or its extension. This runner is neither: reading it
    /// here threw, and the rest of FeatureUITests on iOS never ran.
    @Test func onlyAnAppReadsTheSystem() {
        #expect(PassportNotifications.isAppBundle(URL(fileURLWithPath: "/x/Plain.app")))
        #expect(PassportNotifications.isAppBundle(URL(fileURLWithPath: "/x/Plain.app/PlugIns/PlainShare.appex")))
        #expect(!PassportNotifications.isAppBundle(Bundle.main.bundleURL))
    }
}
#endif
