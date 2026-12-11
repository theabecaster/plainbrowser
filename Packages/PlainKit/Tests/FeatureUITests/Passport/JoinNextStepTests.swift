#if os(iOS)
import BrowserCore
import DesignSystem
import Messages
import Testing
@testable import FeatureUI

/// Use Another Device's failures on the old device (key-recovery-design §4.2): each says what
/// happened and offers the one way on, never a lone OK where something here can be done.
@MainActor
@Suite struct JoinNextStepTests {
    let request = JoinRequest(joinID: "j", isPad: false, text: "plainjoin1:x")

    /// Under Reduce Motion the join sheets move and resize nothing (ui-motion §4.4): the layout
    /// changes at once, and only the code's square, whose frame never changes, crossfades.
    @Test func reduceMotionMovesNothing() {
        #expect(JoinMotion.layout(reduceMotion: true) == nil)
        #expect(JoinMotion.fade(reduceMotion: true) == Motion.crossfadeAnimation)
        #expect(JoinMotion.layout(reduceMotion: false) == Motion.content)
        #expect(JoinMotion.fade(reduceMotion: false) == nil)
    }

    /// Under Reduce Motion the Passport's setup rows, its scan row and its own scroll to Start
    /// Fresh snap; a crossfade's curve would still move the content.
    @Test func reduceMotionMovesNoPassportLayout() {
        #expect(PassportMotion.layout(reduceMotion: true) == nil)
        #expect(PassportMotion.layout(reduceMotion: false) == Motion.reflow)
    }

    /// The scanner (Scan Code, Scan Again) covers the screen only in a compact window; on an
    /// iPad it is a sheet over the Passport's form sheet, whatever size class the sheet reports.
    @Test func theScannerCoversTheScreenOnlyOnAPhone() {
        #expect(ScannerPresentation.coversScreen(windowIsRegular: true) == false)
        #expect(ScannerPresentation.coversScreen(windowIsRegular: false))
    }

    /// The spinner while a scanned code is checked has a name for VoiceOver.
    @Test func theCheckingSpinnerIsNamed() {
        #expect(JoinWording.checkingCode == "Checking code")
    }

    /// No word before the wait ran out: no code to scan, so OK; the line says where to look. A
    /// check that failed says so, not "Couldn't send.": nothing was sent.
    @Test func anUnconfirmedJoinPointsToTheNewDevice() {
        #expect(JoinAllowView.nextStep(.unconfirmed(isPad: false)) == .ok)
        #expect(JoinWording.unconfirmed(isPad: false) == "Your iPhone may still be setting up.")
        #expect(JoinWording.unconfirmedLine(isPad: true) == "Check Messages on your iPad.")
        #expect(JoinAllowView.refusalTitle(.failed, retry: .check("code")) == "Couldn't check this code.")
        #expect(JoinAllowView.refusalTitle(.failed, retry: .ask(request)) == "Couldn't send.")
    }

    /// The new device closed its code: it has none now. The line says how to get one there, and
    /// Scan Again opens the scanner for it.
    @Test func aClosedCodeSaysHowToGetANewOne() {
        #expect(JoinAllowView.nextStep(.stopped(isPad: false)) == .scanAgain)
        #expect(JoinWording.stopped(isPad: false) == "Your iPhone closed its code.")
        #expect(JoinWording.stoppedLine(isPad: true) == "On your iPad, tap Use Another Device, then scan.")
    }

    /// A spent or wrong code, or a new device that did not finish: Scan Again, for its new code.
    @Test func aSpentOrWrongCodeScansAgain() {
        for refusal in [JoinRefusal.expired, .used, .otherAccount] {
            #expect(JoinAllowView.nextStep(.refused(refusal)) == .scanAgain, "\(refusal)")
        }
        #expect(JoinAllowView.nextStep(.notFinished(isPad: false)) == .scanAgain)
    }

    /// The network failed: Try Again repeats the step that failed. A failed check checks the same
    /// code again; a failed send asks again (and confirms the owner again).
    @Test func aNetworkFailureTriesTheSameStepAgain() {
        for refusal in [JoinRefusal.offline, .failed] {
            #expect(JoinAllowView.nextStep(.refused(refusal, retry: .check("code"))) == .tryAgain(.checking("code")))
            #expect(JoinAllowView.nextStep(.refused(refusal, retry: .ask(request))) == .tryAgain(.ask(request)))
            #expect(JoinAllowView.nextStep(.refused(refusal)) == .scanAgain)
        }
    }

    /// The way on is somewhere else (the account is full, or this device is not set up or signed
    /// in): OK, back to the Passport, with the line or title saying where.
    @Test func aFailureFixedElsewhereIsOK() {
        #expect(JoinAllowView.nextStep(.refused(.tooManyDevices)) == .ok)
        #expect(JoinWording.refusalLine(.tooManyDevices) != nil)
        #expect(JoinAllowView.nextStep(.refused(.notSetUp)) == .ok)
        #expect(JoinAllowView.nextStep(.refused(.signedOut)) == .ok)
    }

    /// An expired or used code says where the new one comes from; the wrong account says what
    /// fixes it.
    @Test func aRefusalSaysWhereTheWayOnIs() {
        #expect(JoinWording.refusalLine(.expired) == "The new code is on your other device.")
        #expect(JoinWording.refusalLine(.used) == "The new code is on your other device.")
        #expect(JoinWording.refusalLine(.otherAccount) == "Use the same account on both devices.")
        #expect(JoinWording.notFinishedLine(isPad: true) == "Scan the new code on your iPad.")
    }

    /// No way on while it works or after it worked.
    @Test func noButtonsWhileItWorks() {
        #expect(JoinAllowView.nextStep(.checking("code")) == nil)
        #expect(JoinAllowView.nextStep(.ask(request)) == nil)
        #expect(JoinAllowView.nextStep(.sending(request)) == nil)
        #expect(JoinAllowView.nextStep(.done(isPad: false)) == nil)
    }

    /// Scan Again's route: the question closes first, and the scanner opens only once it has gone
    /// (a cover asked for while a sheet leaves is dropped).
    @Test func scanAgainClosesTheQuestionThenOpensTheScanner() {
        let coordinator = PassportCoordinator(service: PassportFixtureService.signedIn(), authorizer: ScriptedAuthorizer(), environment: .dev)
        coordinator.joinAllow = JoinAllowSheet(phase: .refused(.expired))
        coordinator.scanAgain()
        #expect(coordinator.joinAllow == nil)
        #expect(!coordinator.showsScanner, "the scanner opened under the leaving sheet")
        coordinator.joinAllowDismissed()
        // The camera's access decides between the scanner and its toast, as the Scan row's tap.
        switch PassportCamera.access {
        case .allowed, .notDetermined: #expect(coordinator.showsScanner)
        case .restricted, .denied, .servicesOff: #expect(coordinator.toast != nil)
        }
        // Once only: a later dismissal (Done) opens nothing.
        coordinator.showsScanner = false
        coordinator.toast = nil
        coordinator.joinAllowDismissed()
        #expect(!coordinator.showsScanner)
    }

    /// A ban that lands while a join question is up: the question goes, and a Scan Again on its
    /// way opens nothing over the notice (review final33).
    @Test func aBanClosesTheJoinQuestion() {
        let coordinator = PassportCoordinator(service: PassportFixtureService.signedIn(), authorizer: ScriptedAuthorizer(), environment: .dev)
        coordinator.joinAllow = JoinAllowSheet(phase: .refused(.expired))
        coordinator.scanAgain()
        coordinator.joinAllow = JoinAllowSheet(phase: .refused(.expired))
        coordinator.showBanNotice()
        #expect(coordinator.joinAllow == nil)
        coordinator.joinAllowDismissed()
        #expect(!coordinator.showsScanner, "the scanner opened over the ban notice")
    }

    /// Done and OK close the question and open nothing.
    @Test func doneOpensNothing() {
        let coordinator = PassportCoordinator(service: PassportFixtureService.signedIn(), authorizer: ScriptedAuthorizer(), environment: .dev)
        coordinator.joinAllow = JoinAllowSheet(phase: .refused(.expired))
        coordinator.joinAllow = nil
        coordinator.joinAllowDismissed()
        #expect(!coordinator.showsScanner)
        #expect(coordinator.toast == nil)
    }
}
#endif
