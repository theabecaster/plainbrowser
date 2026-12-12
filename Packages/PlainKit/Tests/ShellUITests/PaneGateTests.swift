#if canImport(UIKit)
import BrowserCore
@testable import ShellUI
import Testing

/// `SidePaneUIState`'s side-pane gate: gated changes apply only while their ticket is current,
/// any real ungated change invalidates earlier tickets, and a refused gated change touches neither
/// the pane state nor the gate generation.
@MainActor
@Suite struct PaneGateTests {
    @Test func gatedSetAppliesWithCurrentTicketAndBumpsGate() {
        let state = SidePaneUIState()
        var changes = 0
        state.onChange = { changes += 1 }
        let ticket = state.ticket()

        let applied = state.set(requested: true, section: .messages, ifCurrent: ticket, door: "test")
        #expect(applied)
        #expect(state.isRequested)
        #expect(state.section == .messages)
        #expect(changes == 1)
        #expect(!state.intents.isCurrent(ticket))
    }

    @Test func gatedSetRefusesAfterUngatedChangeWithoutChangingState() {
        let state = SidePaneUIState()
        let beforeOpen = state.ticket()
        state.set(requested: true, section: .messages)

        var changes = 0
        state.onChange = { changes += 1 }
        let refusedAfterOpen = state.set(requested: false, ifCurrent: beforeOpen, door: "test")
        #expect(!refusedAfterOpen)
        #expect(state.isRequested)
        #expect(state.section == .messages)
        #expect(changes == 0)

        let beforeSection = state.ticket()
        state.set(section: .history)
        changes = 0
        let refusedAfterSection = state.set(requested: false, section: .reader, ifCurrent: beforeSection, door: "test")
        #expect(!refusedAfterSection)
        #expect(state.isRequested)
        #expect(state.section == .history)
        #expect(changes == 0)
    }

    @Test func refusedGatedSetDoesNotBumpGate() {
        let state = SidePaneUIState()
        let stale = state.ticket()
        state.set(requested: true, section: .messages)
        let current = state.ticket()
        let generationBefore = state.intents.generation

        let refused = state.set(requested: false, ifCurrent: stale, door: "test")
        #expect(!refused)
        #expect(state.intents.generation == generationBefore)
        #expect(state.intents.isCurrent(current))

        let applied = state.set(requested: false, ifCurrent: current, door: "test")
        #expect(applied)
        #expect(!state.isRequested)
    }

    @Test func ungatedNoOpDoesNotBumpGate() {
        let state = SidePaneUIState()
        state.set(requested: true, section: .history)
        let ticket = state.ticket()
        let generationBefore = state.intents.generation

        state.set(requested: true, section: .history)
        #expect(state.intents.generation == generationBefore)
        #expect(state.intents.isCurrent(ticket))
    }
}
#endif
