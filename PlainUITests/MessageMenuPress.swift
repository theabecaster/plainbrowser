import XCTest

extension XCUIApplication {
    /// Opens the menu of one of the user's own messages and waits for `item` in it; true when it
    /// shows. The press lands on the message's text, near the bubble's trailing top, on a plain
    /// message (not a reply, whose quote is its own target) wholly on screen and clear of Jump to
    /// Latest, which floats over the history's trailing corner: a press at the row's trailing end
    /// landed on Jump on the iPhone SE and missed on the Duo's outer screen (final batch,
    /// 2026-12-06). A press that brings no menu tries the next message.
    func openOwnMessageMenu(showing item: String, file: StaticString = #filePath, line: UInt = #line) -> Bool {
        let history = descendants(matching: .any).matching(identifier: "chat.messages").allElementsBoundByIndex
            .first { $0.isHittable } ?? descendants(matching: .any)["chat.messages"].firstMatch
        var tried: [CGRect] = []
        for _ in 0..<4 {
            let jump = descendants(matching: .any)["chat.jump"].firstMatch
            let covered = jump.exists && jump.isHittable ? jump.frame.insetBy(dx: -8, dy: -8) : .null
            let own = descendants(matching: .any).matching(identifier: "chat.bubble.own").allElementsBoundByIndex
                .filter { $0.isHittable && history.frame.contains($0.frame) && !tried.contains($0.frame) }
            let point: (XCUIElement) -> CGPoint = { CGPoint(x: $0.frame.maxX - 36, y: $0.frame.minY + min(20, $0.frame.height / 2)) }
            let clear = own.filter { !covered.contains(point($0)) }
            let pick = clear.last { !$0.label.contains("Reply: ") } ?? clear.last
            guard let pick else {
                // Nothing wholly on screen: the history further up has some.
                history.swipeDown()
                RunLoop.current.run(until: Date().addingTimeInterval(1.2))
                continue
            }
            tried.append(pick.frame)
            let frame = pick.frame
            pick.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: frame.width - 36, dy: min(20, frame.height / 2)))
                .press(forDuration: 1.0)
            if descendants(matching: .any)[item].firstMatch.waitForExistence(timeout: 4) { return true }
        }
        XCTFail("no own message's menu showed \(item)", file: file, line: line)
        return false
    }
}
