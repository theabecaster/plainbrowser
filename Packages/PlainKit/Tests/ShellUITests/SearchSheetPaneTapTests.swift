#if os(iOS)
@testable import ShellUI
import Storage
import Testing
import UIKit

/// Tapping the visible side pane while the search sheet is open passes through the sheet's
/// background to the pane: non-text touches close the sheet at once on touch-down so pane controls
/// checking `isEditingAddress` can act, while touches on an editable text input wait for lift and
/// record `.messages` after editing ended only when that input holds first responder. The mid-open
/// case is covered by `PlainUITests/SidePaneSheetTapTests/testATapOnThePaneWhileTheSheetOpensClosesItAndActs`
/// through `-PlainSheetPaneTapAfter`, because the package test host gives the spring no display ticks.
@MainActor
struct SearchSheetPaneTapTests {
    // MARK: Pass-through decision

    @Test func passesToPaneOnlyInsideANonEmptyPaneFrame() {
        let paneFrame = CGRect(x: 700, y: 0, width: 332, height: 800)

        #expect(SearchSheetGeometry.passesToPane(CGPoint(x: 860, y: 400), paneFrame: paneFrame))
        #expect(SearchSheetGeometry.passesToPane(CGPoint(x: 700, y: 0), paneFrame: paneFrame))
        #expect(!SearchSheetGeometry.passesToPane(CGPoint(x: 699, y: 400), paneFrame: paneFrame))
        #expect(!SearchSheetGeometry.passesToPane(CGPoint(x: 100, y: 200), paneFrame: paneFrame))

        // Phone or hidden pane: no pane frame passes nothing through.
        #expect(!SearchSheetGeometry.passesToPane(CGPoint(x: 860, y: 400), paneFrame: nil))
        #expect(!SearchSheetGeometry.passesToPane(CGPoint(x: 0, y: 0), paneFrame: .zero))
        #expect(!SearchSheetGeometry.passesToPane(CGPoint(x: 700, y: 200), paneFrame: CGRect(x: 700, y: 0, width: 0, height: 800)))
    }

    // MARK: SearchSheet hit testing

    @Test func searchSheetHitTestPassesOnlyBackgroundPointsInPane() {
        let sheet = SearchSheet(frame: CGRect(x: 0, y: 0, width: 1032, height: 800))
        let paneFrame = CGRect(x: 700, y: 0, width: 332, height: 800)
        sheet.passesTouch = { SearchSheetGeometry.passesToPane($0, paneFrame: paneFrame) }
        sheet.place(SheetPlacement(
            style: .dropdown,
            card: CGRect(x: 80, y: 12, width: 560, height: 788),
            field: CGRect(x: 88, y: 20, width: 460, height: 44),
            travel: 0,
            closedHeight: 60,
            showsCancel: true
        ))
        sheet.setProgress(1)
        sheet.layoutIfNeeded()

        // Background over the side pane lets the touch reach the pane underneath.
        #expect(sheet.hitTest(CGPoint(x: 860, y: 400), with: nil) == nil)
        // Background outside the side pane stays with the sheet as an outside tap.
        #expect(sheet.hitTest(CGPoint(x: 30, y: 400), with: nil) === sheet)
        #expect(sheet.hitTest(CGPoint(x: 670, y: 400), with: nil) === sheet)
        // The card itself never passes touches through, even if `passesTouch` would allow the point.
        #expect(!sheet.card.frame.isEmpty)
        let cardCenter = CGPoint(x: sheet.card.frame.midX, y: sheet.card.frame.midY)
        #expect(sheet.hitTest(cardCenter, with: nil) != nil)
        sheet.passesTouch = { _ in true }
        #expect(sheet.hitTest(cardCenter, with: nil) != nil)
    }

    @Test func touchWatcherNeverInterferesWithPaneGestures() {
        let watcher = SidePaneTouchWatcher(target: nil, action: nil)
        let other = UIPanGestureRecognizer()

        #expect(!watcher.cancelsTouchesInView)
        #expect(!watcher.delaysTouchesBegan)
        #expect(!watcher.delaysTouchesEnded)
        #expect(!watcher.canPrevent(other))
        #expect(!watcher.canBePrevented(by: other))
        #expect(watcher.gestureRecognizer(watcher, shouldRecognizeSimultaneouslyWith: other))
    }

    /// A touch on a control waits for its lift to close the search (the control then acts on
    /// the same lift, where the finger left it); a touch on anything else closes it at once.
    /// After every block already on the main queue (the lift's close among them).
    private static func nextMainTurn() async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in DispatchQueue.main.async { done.resume() } }
    }

    @Test func aControlTouchClosesTheSearchAtTheLift() async {
        let watcher = SidePaneTouchWatcher(target: nil, action: nil)
        var nonText = 0, lifts = 0
        watcher.shouldTrack = { true }
        watcher.onNonTextBegin = { nonText += 1 }
        watcher.onControlLift = { lifts += 1 }
        let button = UIButton()
        let label = UILabel()
        button.addSubview(label)

        #expect(watcher.began(on: [label]), "a touch inside a control is tracked to its lift")
        #expect(nonText == 0, "nothing closes at the touch-down")
        #expect(SidePaneTouchWatcher.isControl(label))
        #expect(!SidePaneTouchWatcher.isControl(UIView()))

        let disabled = UIButton()
        disabled.isEnabled = false
        #expect(!SidePaneTouchWatcher.isControl(disabled), "a disabled control acts on nothing")

        // The lift closes the search on the next turn of the main loop, after the control acts.
        watcher.debugLiftControl()
        #expect(lifts == 0, "nothing closes before the control's own action")
        await Self.nextMainTurn()
        #expect(lifts == 1, "the search closes right after the lift")
        watcher.debugLiftControl()
        await Self.nextMainTurn()
        #expect(lifts == 1, "one lift, one close")

        let plain = SidePaneTouchWatcher(target: nil, action: nil)
        var plainNonText = 0
        plain.shouldTrack = { true }
        plain.onNonTextBegin = { plainNonText += 1 }
        #expect(!plain.began(on: [UIView()]), "a touch on a plain view closes at once")
        #expect(plainNonText == 1)
    }

    @Test func textInputClassificationMatchesEditableTextViewsAndFields() {
        let editableTextView = UITextView()
        let textViewChild = UIView()
        editableTextView.addSubview(textViewChild)

        let readOnlyTextView = UITextView()
        readOnlyTextView.isEditable = false
        let readOnlyChild = UIView()
        readOnlyTextView.addSubview(readOnlyChild)

        let enabledTextField = UITextField()
        let textFieldChild = UIView()
        enabledTextField.addSubview(textFieldChild)

        let disabledTextField = UITextField()
        disabledTextField.isEnabled = false

        let button = UIButton()

        #expect(SidePaneTouchWatcher.isTextInput(editableTextView))
        #expect(SidePaneTouchWatcher.isTextInput(textViewChild))
        #expect(SidePaneTouchWatcher.editableTextInput(for: textViewChild) === editableTextView)
        #expect(!SidePaneTouchWatcher.isTextInput(readOnlyTextView))
        #expect(!SidePaneTouchWatcher.isTextInput(readOnlyChild))

        #expect(SidePaneTouchWatcher.isTextInput(enabledTextField))
        #expect(SidePaneTouchWatcher.isTextInput(textFieldChild))
        #expect(SidePaneTouchWatcher.editableTextInput(for: textFieldChild) === enabledTextField)
        #expect(!SidePaneTouchWatcher.isTextInput(disabledTextField))

        #expect(!SidePaneTouchWatcher.isTextInput(button))
        #expect(!SidePaneTouchWatcher.isTextInput(nil))
    }

    @Test func mixedTouchBatchIsTreatedAsNonTextAndClosesAtOnce() {
        let textField = UITextField()
        let button = UIButton()

        let batches: [[UIView?]] = [[textField, button], [button, textField]]
        for batch in batches {
            let watcher = SidePaneTouchWatcher(target: nil, action: nil)
            watcher.shouldTrack = { true }
            var textBegins: [UIView] = []
            var nonTextBegins = 0
            watcher.onTextInputBegin = { textBegins.append($0) }
            watcher.onNonTextBegin = { nonTextBegins += 1 }

            #expect(!watcher.began(on: batch))
            #expect(textBegins.isEmpty)
            #expect(nonTextBegins == 1)
            #expect(watcher.trackedTextInput == nil)
        }

        // A pure text-input batch keeps tracking; a later mixed batch closes at once.
        let watcher = SidePaneTouchWatcher(target: nil, action: nil)
        watcher.shouldTrack = { true }
        var textBegins: [UIView] = []
        var nonTextBegins = 0
        watcher.onTextInputBegin = { textBegins.append($0) }
        watcher.onNonTextBegin = { nonTextBegins += 1 }

        #expect(watcher.began(on: [textField]))
        #expect(textBegins.count == 1)
        #expect(textBegins.first === textField)
        #expect(nonTextBegins == 0)
        #expect(watcher.trackedTextInput === textField)

        #expect(!watcher.began(on: [textField, button]))
        #expect(textBegins.count == 1)
        #expect(nonTextBegins == 1)
        #expect(watcher.trackedTextInput == nil)
    }

    // MARK: Headless routing (no window or WebKit)

    @Test func paneTouchPathDoesNothingWhileNotEditing() throws {
        let browser = try Self.makeBrowser()
        browser.applyEditingLayout(false, animated: false)
        #expect(!browser.isEditingAddress)
        #expect(!browser.sheetUI.paneTouchPending)
        #expect(browser.sheetUI.pendingPaneTextInput == nil)

        browser.paneTouchDidBegin(on: UIButton())
        browser.paneTouchDidBegin(on: FakeTextField())
        browser.paneTouchedWhileSearching()
        browser.dismissSearchSheet(.messages)
        #expect(!browser.searchSheetPassesTouchToSidePane(at: CGPoint(x: 860, y: 400)))
        #expect(!browser.isEditingAddress)
        #expect(!browser.sheetUI.paneTouchPending)
        #expect(browser.sheetUI.pendingPaneTextInput == nil)
        #if DEBUG
        #expect(browser.sheetUI.debugLastDismissal == nil)
        #endif
    }

    @Test func nonTextPaneTouchBeginClosesSheetAtOnceAndLaterLiftRecordsNothing() throws {
        let browser = try Self.makeBrowser()
        #expect(browser.isEditingAddress)

        // Touch-down on a pane control closes the sheet immediately so controls checking
        // `isEditingAddress` can act in the same tap.
        browser.paneTouchDidBegin(on: UIButton())

        #expect(!browser.isEditingAddress)
        #expect(!browser.sheetUI.paneTouchPending)
        #expect(browser.sheetUI.pendingPaneTextInput == nil)
        #if DEBUG
        #expect(browser.sheetUI.debugLastDismissal == .messages)
        browser.sheetUI.debugLastDismissal = nil
        browser.textFieldDidEndEditing(browser.pill.textField)
        browser.paneTouchedWhileSearching()
        #expect(browser.sheetUI.debugLastDismissal == nil)
        #endif
    }

    @Test func textInputTouchClosesSheetOnLiftWhenInputDidNotTakeFocus() throws {
        let browser = try Self.makeBrowser()
        #expect(browser.isEditingAddress)

        let input = FakeTextField()
        browser.paneTouchDidBegin(on: input)
        #expect(browser.isEditingAddress)
        #expect(browser.sheetUI.paneTouchPending)
        #expect(browser.sheetUI.pendingPaneTextInput === input)

        // Still editing at lift (the input did not take first responder): close with `.messages`.
        browser.paneTouchedWhileSearching()
        browser.textFieldDidEndEditing(browser.pill.textField)

        #expect(!browser.isEditingAddress)
        #expect(!browser.sheetUI.paneTouchPending)
        #expect(browser.sheetUI.pendingPaneTextInput == nil)
        #if DEBUG
        #expect(browser.sheetUI.debugLastDismissal == .messages)
        // Pending state is consumed, so a repeat callback records nothing.
        browser.sheetUI.debugLastDismissal = nil
        browser.paneTouchedWhileSearching()
        #expect(browser.sheetUI.debugLastDismissal == nil)
        #endif
    }

    @Test func textInputTouchRecordsMessagesOnceWhenInputTakesFirstResponderBeforeLift() throws {
        let browser = try Self.makeBrowser()
        #expect(browser.isEditingAddress)

        let input = FakeTextField()
        let inner = UIView()
        input.addSubview(inner)
        browser.paneTouchDidBegin(on: inner)
        #expect(browser.isEditingAddress)
        #expect(browser.sheetUI.paneTouchPending)
        #expect(browser.sheetUI.pendingPaneTextInput === input)

        // Pane's text input takes first responder before lift: editing ends first, then lift
        // proves the remembered input holds focus and records `.messages` once.
        input.fakeFirstResponder = true
        browser.textFieldDidEndEditing(browser.pill.textField)
        #expect(!browser.isEditingAddress)
        #expect(browser.sheetUI.paneTouchPending)
        #if DEBUG
        #expect(browser.sheetUI.debugLastDismissal == nil)
        #endif

        browser.paneTouchedWhileSearching()
        #expect(!browser.isEditingAddress)
        #expect(!browser.sheetUI.paneTouchPending)
        #expect(browser.sheetUI.pendingPaneTextInput == nil)
        #if DEBUG
        #expect(browser.sheetUI.debugLastDismissal == .messages)
        // Pending state is consumed, so a repeat callback records nothing.
        browser.sheetUI.debugLastDismissal = nil
        browser.paneTouchedWhileSearching()
        #expect(browser.sheetUI.debugLastDismissal == nil)
        #endif
    }

    @Test func textInputTouchRecordsNothingWhenEditingEndedWithoutInputTakingFocus() throws {
        let browser = try Self.makeBrowser()
        #expect(browser.isEditingAddress)

        let input = FakeTextField()
        browser.paneTouchDidBegin(on: input)
        #expect(browser.sheetUI.paneTouchPending)
        #expect(browser.sheetUI.pendingPaneTextInput === input)

        // Editing ended some other way (e.g. hardware-keyboard submit) while the finger was held
        // on the pane's field: the input is not first responder at lift, so `.messages` is not
        // recorded.
        browser.textFieldDidEndEditing(browser.pill.textField)
        #expect(!browser.isEditingAddress)
        #expect(!input.isFirstResponder)

        browser.paneTouchedWhileSearching()
        #expect(!browser.sheetUI.paneTouchPending)
        #expect(browser.sheetUI.pendingPaneTextInput == nil)
        #if DEBUG
        #expect(browser.sheetUI.debugLastDismissal == nil)
        #endif
    }

    @Test func explicitDismissalConsumesPendingPaneTouch() throws {
        let browser = try Self.makeBrowser()
        #expect(browser.isEditingAddress)

        let input = FakeTextField()
        browser.paneTouchDidBegin(on: input)
        browser.dismissSearchSheet(.escape)
        #expect(!browser.isEditingAddress)
        #expect(!browser.sheetUI.paneTouchPending)
        #expect(browser.sheetUI.pendingPaneTextInput == nil)

        // A later lift from that pane touch cannot overwrite the explicit dismissal reason.
        input.fakeFirstResponder = true
        browser.paneTouchedWhileSearching()
        #if DEBUG
        #expect(browser.sheetUI.debugLastDismissal == .escape)
        #endif
    }

    @Test func paneTouchCancelClearsPendingState() throws {
        let browser = try Self.makeBrowser()
        let input = FakeTextField()
        browser.paneTouchDidBegin(on: input)
        #expect(browser.sheetUI.paneTouchPending)
        #expect(browser.sheetUI.pendingPaneTextInput === input)

        browser.paneTouchDidCancel()
        #expect(!browser.sheetUI.paneTouchPending)
        #expect(browser.sheetUI.pendingPaneTextInput == nil)
    }

    // MARK: Helpers

    private final class FakeTextField: UITextField {
        var fakeFirstResponder = false
        override var isFirstResponder: Bool { fakeFirstResponder }
    }

    private static func makeBrowser() throws -> BrowserViewController {
        let database = try AppDatabase.inMemory()
        let stores = AppStores(database: { database }, profileData: ProfileDataLocation(directory: nil))
        let session = BrowserSession(database: { database }, stores: stores, tabStates: nil)
        let data = LiveAddressBarData()
        let sheets = FeatureSheets(addressBar: data)
        let browser = BrowserViewController(session: session, data: data, sheets: sheets, launch: .search, onLaunchReady: {})
        browser.loadViewIfNeeded()
        return browser
    }
}
#endif
