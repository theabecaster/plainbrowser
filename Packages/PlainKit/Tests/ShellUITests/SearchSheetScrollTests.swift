#if canImport(UIKit)
import BrowserCore
import DesignSystem
@testable import ShellUI
import Testing
import UIKit

/// The search sheet's scrolling rows and empty-tab Messages button (owner, 2026-12-13).
@MainActor
struct SearchSheetScrollTests {
    /// A pan recognizer whose velocity and location can be driven in unit tests without a simulator touch.
    private final class StubPan: UIPanGestureRecognizer {
        var stubVelocity = CGPoint.zero
        var stubLocation: (point: CGPoint, view: UIView)?

        override func velocity(in view: UIView?) -> CGPoint { stubVelocity }

        override func location(in view: UIView?) -> CGPoint {
            guard let stubLocation else { return super.location(in: view) }
            return stubLocation.view.convert(stubLocation.point, to: view)
        }
    }

    private func makeSuggestions(_ prefix: String, count: Int = FixedChoices.maxAddressBarSuggestions) -> [AddressBarSuggestion] {
        (0..<count).map { .search("\(prefix) \($0)") }
    }

    /// Places a `SearchSheet` inside a window with a short card (simulating the space above the
    /// keyboard) so 8 rows overflow the rows scroll view.
    private func makeSheet(
        style: SheetPlacement.Style = .sheet,
        cardHeight: CGFloat = 220,
        showsCancel: Bool = false,
        showsMessages: Bool = false,
        pan: UIPanGestureRecognizer = UIPanGestureRecognizer()
    ) -> (UIWindow, SearchSheet) {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.isHidden = false
        let sheet = SearchSheet(frame: window.bounds, pan: pan)
        window.addSubview(sheet)
        // Lay out once first so `keyboardProbe` settles at the bottom of the sheet.
        window.layoutIfNeeded()

        let cardY: CGFloat = 120
        let card = CGRect(x: 0, y: cardY, width: 390, height: cardHeight)
        let fieldInsetX: CGFloat = style == .dropdown ? SearchSheet.dropdownMargin : Spacing.m
        let fieldInsetY: CGFloat = style == .dropdown ? SearchSheet.dropdownMargin : SearchSheet.fieldInset
        let trailingRoom = (showsMessages ? SearchSheet.messagesRoom : 0) + (showsCancel ? sheet.cancelWidth : 0)
        let field = CGRect(
            x: card.minX + fieldInsetX,
            y: card.minY + fieldInsetY,
            width: card.width - 2 * fieldInsetX - trailingRoom,
            height: 48
        )
        sheet.place(SheetPlacement(
            style: style,
            card: card,
            field: field,
            travel: style == .sheet ? 400 : 0,
            closedHeight: style == .dropdown ? field.height + 2 * SearchSheet.dropdownMargin : 0,
            showsCancel: showsCancel,
            showsMessages: showsMessages
        ))
        sheet.setProgress(1)
        window.layoutIfNeeded()
        return (window, sheet)
    }

    /// In a rows area too short for 8 rows, every suggestion stays visible and tappable, and the
    /// rows scroll view's content is taller than its bounds so the rest can be reached by scrolling.
    /// Fails on the old "whole rows only" implementation that hid rows past the clip's bottom.
    @Test func allEightSuggestionsShowAndScrollInAShortArea() {
        let (window, sheet) = makeSheet(cardHeight: 220)
        defer { window.isHidden = true }

        sheet.show(makeSuggestions("plain"))
        sheet.applyPendingNow()
        window.layoutIfNeeded()

        #expect(sheet.shownRows.count == FixedChoices.maxAddressBarSuggestions)
        #expect(sheet.rowsScroll.bounds.height > 0 && sheet.rowsScroll.bounds.height < 200)
        #expect(sheet.rowsScroll.contentSize.height > sheet.rowsScroll.bounds.height)
        #expect(sheet.rowsScroll.keyboardDismissMode == .none)
        #expect(!sheet.rowsScroll.delaysContentTouches)

        for (index, row) in sheet.shownRows.enumerated() {
            #expect(!row.isHidden, "row \(index) must not be hidden")
            #expect(row.alpha == 1, "row \(index) must be opaque")
            #expect(row.isUserInteractionEnabled, "row \(index) must be tappable")
            #expect(!row.accessibilityElementsHidden, "row \(index) must stay reachable to accessibility")
        }
    }

    /// Pull-down-to-close from inside the rows only begins when the rows are at the top and the
    /// drag is downward; while scrolled down, dragging inside the rows scrolls them back up, while
    /// dragging from the grabber band still closes the sheet.
    @Test func pullDownPanOnlyBeginsAtTopOfRows() {
        let pan = StubPan()
        let (window, sheet) = makeSheet(cardHeight: 220, pan: pan)
        defer { window.isHidden = true }

        sheet.show(makeSuggestions("scroll"))
        sheet.applyPendingNow()
        window.layoutIfNeeded()

        let rowsCenterInCard = sheet.content.convert(
            CGPoint(x: sheet.rowsScroll.frame.midX, y: sheet.rowsScroll.frame.midY), to: sheet.card
        )
        let grabberInCard = CGPoint(x: sheet.card.bounds.midX, y: SearchSheet.fieldInset / 2)

        pan.stubLocation = (rowsCenterInCard, sheet.card)
        pan.stubVelocity = CGPoint(x: 0, y: 400)
        #expect(sheet.gestureRecognizerShouldBegin(pan), "downward drag at top closes the sheet")

        sheet.rowsScroll.contentOffset = CGPoint(x: 0, y: 48)
        #expect(!sheet.gestureRecognizerShouldBegin(pan), "downward drag while scrolled must scroll rows, not close")

        pan.stubLocation = (grabberInCard, sheet.card)
        #expect(sheet.gestureRecognizerShouldBegin(pan), "downward drag from grabber band closes even while rows are scrolled")

        pan.stubLocation = (rowsCenterInCard, sheet.card)
        sheet.rowsScroll.contentOffset = .zero
        pan.stubVelocity = CGPoint(x: 0, y: -400)
        #expect(!sheet.gestureRecognizerShouldBegin(pan), "upward drag scrolls rows")

        pan.stubVelocity = CGPoint(x: 400, y: 100)
        #expect(!sheet.gestureRecognizerShouldBegin(pan), "sideways drag does not close the sheet")
    }

    /// Pull-to-close is `.sheet` only: in a top-bar `.dropdown`, `pan` never begins so downward
    /// drags at the top of the rows reach the rows scroll view.
    @Test func dropdownPanNeverBegins() {
        let pan = StubPan()
        let (window, sheet) = makeSheet(style: .dropdown, cardHeight: 220, showsCancel: true, pan: pan)
        defer { window.isHidden = true }

        sheet.show(makeSuggestions("dropdown"))
        sheet.applyPendingNow()
        window.layoutIfNeeded()

        pan.stubVelocity = CGPoint(x: 0, y: 400)
        #expect(sheet.isRowsAtTop)
        #expect(!sheet.gestureRecognizerShouldBegin(pan), "dropdown must never begin pull-to-close pan")
    }

    /// In a top-bar dropdown, Messages and Cancel share the trailing room without shrinking the
    /// field: Cancel hides first when both do not fit, and Messages hides too when it alone does
    /// not fit.
    @Test func dropdownTrailingHidesCancelFirstThenMessages() {
        let messages = SearchSheet.messagesRoom
        let cancel: CGFloat = 70

        let both = SearchSheetGeometry.dropdownTrailing(
            wantsMessages: true, messagesWidth: messages, cancelWidth: cancel, available: messages + cancel
        )
        #expect(both.showsMessages && both.showsCancel)

        let messagesOnly = SearchSheetGeometry.dropdownTrailing(
            wantsMessages: true, messagesWidth: messages, cancelWidth: cancel, available: messages
        )
        #expect(messagesOnly.showsMessages && !messagesOnly.showsCancel)

        let neither = SearchSheetGeometry.dropdownTrailing(
            wantsMessages: true, messagesWidth: messages, cancelWidth: cancel, available: messages - 10
        )
        #expect(!neither.showsMessages && !neither.showsCancel)

        let cancelFallback = SearchSheetGeometry.dropdownTrailing(
            wantsMessages: true, messagesWidth: messages, cancelWidth: messages - 12, available: messages - 10
        )
        #expect(!cancelFallback.showsMessages && cancelFallback.showsCancel)

        let (window, sheet) = makeSheet(
            style: .dropdown, showsCancel: neither.showsCancel, showsMessages: neither.showsMessages
        )
        defer { window.isHidden = true }
        #expect(sheet.messagesButton.isHidden)

        let cancelOnly = SearchSheetGeometry.dropdownTrailing(
            wantsMessages: false, messagesWidth: messages, cancelWidth: cancel, available: cancel
        )
        #expect(!cancelOnly.showsMessages && cancelOnly.showsCancel)
    }

    /// Keystrokes reset the scroll position to the top only when the top row changes identity.
    @Test func scrollPositionResetsOnlyWhenFirstRowIdentityChanges() {
        let (window, sheet) = makeSheet(cardHeight: 220)
        defer { window.isHidden = true }

        sheet.show(makeSuggestions("alpha"))
        sheet.applyPendingNow()
        window.layoutIfNeeded()

        sheet.rowsScroll.contentOffset = CGPoint(x: 0, y: 80)

        var sameLead = makeSuggestions("beta")
        sameLead[0] = .search("alpha 0")
        sheet.show(sameLead)
        sheet.applyPendingNow()
        #expect(sheet.rowsScroll.contentOffset.y == 80, "keeping the first row keeps the scroll offset")

        sheet.show(makeSuggestions("gamma"))
        sheet.applyPendingNow()
        #expect(sheet.rowsScroll.contentOffset.y == 0, "a new first row resets the scroll to the top")
    }

    /// The empty-tab Messages button sits beside the field inside the card at 44 pt, fades with
    /// the sheet's progress (never visible at 0), sits between field and Cancel in `.dropdown`,
    /// and updates its VoiceOver value with unread messages.
    @Test func messagesButtonFollowsPlacementProgressAndUnread() {
        let (window, sheet) = makeSheet(style: .sheet, showsMessages: true)
        defer { window.isHidden = true }

        let button = sheet.messagesButton
        #expect(button.accessibilityIdentifier == "search.messages")
        #expect(button.accessibilityLabel == "Messages")
        #expect(!button.isHidden)
        #expect(button.frame.size == CGSize(width: Metrics.tapTarget, height: Metrics.tapTarget))
        let fieldInCard = sheet.placement!.field.offsetBy(dx: -sheet.placement!.card.minX, dy: -sheet.placement!.card.minY)
        #expect(abs(button.frame.midY - fieldInCard.midY) < 0.5)
        #expect(button.frame.minX == fieldInCard.maxX + SearchSheet.messagesGap)
        #expect(sheet.card.bounds.contains(button.frame))

        sheet.setProgress(0)
        #expect(button.alpha == 0)
        sheet.setProgress(1)
        #expect(button.alpha == 1)

        func hasUnreadDot() -> Bool {
            button.subviews.compactMap { $0 as? UnreadDot }.contains(where: \.isOn)
        }

        sheet.setMessages(selected: false, unread: MessagesUnread(3))
        #expect(button.accessibilityValue == "3 unread")
        #expect(!button.isActive)
        #expect(!button.accessibilityTraits.contains(.selected))
        #expect(hasUnreadDot())

        sheet.setMessages(selected: true, unread: MessagesUnread(3))
        button.updateConfiguration()
        #expect(button.accessibilityValue == "3 unread")
        #expect(button.isActive)
        #expect(button.accessibilityTraits.contains(.selected))
        #expect(!hasUnreadDot(), "selected face must not show the unread dot")
        #expect(
            button.configuration?.baseForegroundColor?.resolvedColor(with: button.traitCollection)
                == Palette.accentOnPaper.resolvedColor(with: button.traitCollection)
        )

        sheet.setMessages(selected: false, unread: .none)
        #expect(button.accessibilityValue == nil)
        #expect(!button.isActive)
        #expect(!hasUnreadDot())
        #expect(SearchSheet.Dismissal.messages.rawValue == "messages")

        let (dropdownWindow, dropdown) = makeSheet(style: .dropdown, showsCancel: true, showsMessages: true)
        defer { dropdownWindow.isHidden = true }
        let dropdownField = dropdown.placement!.field.offsetBy(
            dx: -dropdown.placement!.card.minX, dy: -dropdown.placement!.card.minY
        )
        let cancelButton = dropdown.card.subviews.first { $0.accessibilityIdentifier == "search.cancel" }
        #expect(!dropdown.messagesButton.isHidden)
        #expect(dropdown.messagesButton.frame.minX >= dropdownField.maxX)
        #expect(cancelButton != nil)
        if let cancelButton {
            #expect(dropdown.messagesButton.frame.maxX <= cancelButton.frame.minX)
        }
        #expect(dropdown.card.bounds.contains(dropdown.messagesButton.frame))

        let (hiddenWindow, hidden) = makeSheet(style: .sheet, showsMessages: false)
        defer { hiddenWindow.isHidden = true }
        #expect(hidden.messagesButton.isHidden)
    }
}
#endif
