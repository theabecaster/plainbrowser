@testable import DesignSystem
import Foundation
import Testing

/// What pops up on its own waits while a menu is open (`MenuPresence`).
@MainActor
struct MenuPresenceTests {
    @Test func aWaiterResumesOnceTheLastMenuEnds() async {
        let first = NSObject(), second = NSObject()
        MenuPresence.opened(first)
        MenuPresence.opened(second)
        // A token that never opened changes nothing.
        MenuPresence.ended(NSObject())
        #expect(MenuPresence.isOpen)
        var resumed = false
        let waiter = Task { @MainActor in
            await MenuPresence.untilClosed()
            resumed = true
        }
        await Task.yield()
        MenuPresence.ended(first)
        await Task.yield()
        #expect(!resumed, "one menu is still open")
        MenuPresence.ended(second)
        await waiter.value
        #expect(resumed && !MenuPresence.isOpen)
        // None open: no wait.
        await MenuPresence.untilClosed()
    }
}
