#if os(iOS)
@testable import ShellUI
import Testing
import UIKit

/// `SidePaneUIState` is the one state "Messages is open" is read from (docs/state-rules.md,
/// principle 9). It changes in one step and says so once, in the same turn.
@MainActor
struct SideRequestTests {
    @Test func aChangeIsToldOnceWithBothValuesIn() {
        let state = SidePaneUIState()
        var seen: [(Bool, SidePaneSection)] = []
        state.onChange = { seen.append((state.isRequested, state.section)) }
        // Never "open on Reader" on the way.
        state.set(requested: true, section: .messages, cause: .user)
        #expect(seen.count == 1)
        #expect(seen.first?.0 == true)
        #expect(seen.first?.1 == .messages)
    }

    @Test func askingForWhatIsTellsNothing() {
        let state = SidePaneUIState()
        state.set(requested: true, section: .history, cause: .user)
        var told = 0
        state.onChange = { told += 1 }
        state.set(requested: true, cause: .user)
        state.set(section: .history, cause: .user)
        state.set(requested: true, section: .history, cause: .user)
        state.set(cause: .user)
        #expect(told == 0)
    }

    @Test func everyRunOfTogglesEndsOnTheLastOne() {
        // As the bar's button does: read the state, ask for the other.
        for count in 1...9 {
            let state = SidePaneUIState()
            var told = 0
            state.onChange = { told += 1 }
            for _ in 0..<count {
                let open = state.isRequested && state.section == .messages
                state.set(requested: !open, section: open ? nil : .messages, cause: .user)
            }
            #expect((state.isRequested && state.section == .messages) == (count % 2 == 1))
            #expect(told == count)
        }
    }

    @Test func closedKeepsTheSectionForTheNextOpen() {
        let state = SidePaneUIState()
        state.set(requested: true, section: .find, cause: .user)
        state.set(requested: false, cause: .user)
        #expect(!state.isRequested)
        #expect(state.section == .find)
    }
}
#endif
