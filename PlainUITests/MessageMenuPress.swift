import XCTest

extension XCUIApplication {
    /// Opens the menu of one of the user's own messages and waits for `item` in it; true when it
    /// shows. The latest own message wholly on screen and clear of Jump to Latest goes first (Edit
    /// is only on recent ones). Jump floats over the history's trailing corner: a press at the
    /// row's trailing end landed on it on the iPhone SE (final batch, 2026-12-06). The press lands
    /// on the message's text near the bubble's trailing end: its first line, or on a reply, under
    /// the quote, which is a target of its own. A press that brings no menu tries the next one up.
    /// `required`: false where the item may rightly be missing (Edit, on recent messages only).
    func openOwnMessageMenu(showing item: String, required: Bool = true, file: StaticString = #filePath, line: UInt = #line) -> Bool {
        let history = descendants(matching: .any).matching(identifier: "chat.messages").allElementsBoundByIndex
            .first { $0.isHittable } ?? descendants(matching: .any)["chat.messages"].firstMatch
        var tried: [CGRect] = []
        // The latest messages first: Jump puts them back on screen when the history was scrolled.
        let jumpFirst = descendants(matching: .any)["chat.jump"].firstMatch
        if jumpFirst.exists, jumpFirst.isHittable {
            jumpFirst.tap()
            RunLoop.current.run(until: Date().addingTimeInterval(1.2))
        }
        for _ in 0..<4 {
            let jump = descendants(matching: .any)["chat.jump"].firstMatch
            let covered = jump.exists && jump.isHittable ? jump.frame.insetBy(dx: -8, dy: -8) : .null
            let own = descendants(matching: .any).matching(identifier: "chat.bubble.own").allElementsBoundByIndex
                .filter { $0.isHittable && history.frame.contains($0.frame) && !tried.contains($0.frame) }
            // The point in the row: its first line, or a reply's text under its quote.
            func offset(_ row: XCUIElement) -> CGVector {
                let height = row.frame.height
                let y = row.label.contains("Reply: ") ? height * 0.7 : min(20, height / 2)
                return CGVector(dx: row.frame.width - 36, dy: y)
            }
            let clear = own.filter { row in
                let at = offset(row)
                return !covered.contains(CGPoint(x: row.frame.minX + at.dx, y: row.frame.minY + at.dy))
            }
            let pick = clear.max { $0.frame.maxY < $1.frame.maxY }
            guard let pick else {
                // Nothing wholly on screen: back to the latest with Jump when it shows (the
                // history was scrolled up, e.g. to put the keyboard away), else further up.
                if jump.exists, jump.isHittable { jump.tap() } else { history.swipeDown() }
                RunLoop.current.run(until: Date().addingTimeInterval(1.2))
                continue
            }
            tried.append(pick.frame)
            pick.coordinate(withNormalizedOffset: .zero).withOffset(offset(pick)).press(forDuration: 1.0)
            if descendants(matching: .any)[item].firstMatch.waitForExistence(timeout: 4) { return true }
            // A menu without the item (Edit is only on recent messages) closes first.
            if descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'chat.menu.'")).firstMatch.exists {
                // On the dimmed history at the leading edge: own messages' menus open at the
                // trailing side, and the header's title would open Info.
                coordinate(withNormalizedOffset: CGVector(dx: 0.06, dy: 0.55)).tap()
                RunLoop.current.run(until: Date().addingTimeInterval(1))
            }
        }
        if required { XCTFail("no own message's menu showed \(item)", file: file, line: line) }
        return false
    }
}

extension XCUIApplication {
    /// Puts a list row's swipe actions away with a tap on the row's own content, on the side away
    /// from the actions (`leading`: the actions shown are the leading ones), and away from the
    /// side pane's seam. A tap at the list's middle landed on the row's own Mute or Delete where
    /// the first row sits there (the Duo's inner screen, 2026-12-06).
    func putRowActionsAway(_ row: XCUIElement, in list: XCUIElement, leading: Bool) {
        let frame = list.frame
        let x = leading ? frame.maxX - 40 : frame.minX + 40
        coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: x, dy: row.frame.midY)).tap()
    }

    /// Swipes a list row sideways from inside the list (`leading`: toward the trailing edge, for
    /// its leading actions). The row's own frame can still read as moved by actions just put
    /// away, and a swipe placed from it started on the side pane's seam, the divider's strip,
    /// and closed the pane (the Duo's inner screen, 2026-12-06).
    func swipeRow(_ row: XCUIElement, in list: XCUIElement, leading: Bool) {
        let frame = list.frame
        let startX = leading ? frame.minX + 60 : frame.maxX - 40
        let start = coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: startX, dy: row.frame.midY))
        let travel = min(200, frame.width * 0.6)
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: leading ? travel : -travel, dy: 0)),
                    withVelocity: .fast, thenHoldForDuration: 0)
    }
}
