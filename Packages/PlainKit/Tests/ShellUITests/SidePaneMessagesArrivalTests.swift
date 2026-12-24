#if canImport(UIKit)
@testable import ShellUI
import Testing
import UIKit

/// Messages in the side pane's picker however the launch goes (TestFlight 2612070846, owner
/// 2026-12-07: "I don't see messages tab at all in the side lane in the iPhone Duo"). The pane open
/// at a cold launch is built before the app's Messages service exists (it comes after the first
/// frame); the picker read that once and never offered Messages.
@MainActor
@Suite(.ownMessages) struct SidePaneMessagesArrivalTests {
    /// A pane in a window, on screen, as a cold launch restores it.
    private func pane(_ offered: @escaping @MainActor () -> [SidePaneSection]) -> (SidePaneController, UIWindow) {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 420, height: 800))
        let pane = SidePaneController(sections: offered)
        window.rootViewController = pane
        window.isHidden = false
        pane.view.frame = window.bounds
        pane.view.layoutIfNeeded()
        return (pane, window)
    }

    /// Built before the service, the pane gains the Messages segment when it arrives, keeping the
    /// section on screen selected.
    @Test func thePaneBuiltBeforeTheServiceGainsMessagesWhenItArrives() {
        var hasService = false
        let (pane, window) = pane { SidePaneSection.shown(messages: hasService) }
        pane.show(.history)
        #expect(!pane.picker.sections.contains(.messages), "no service yet: no section to open")

        hasService = true
        pane.messagesDidArrive()

        #expect(pane.picker.sections == [.reader, .find, .history, .messages])
        #expect(pane.picker.sections[pane.picker.selectedIndex] == .history, "the section on screen stays selected")
        pane.view.layoutIfNeeded()
        let segments = pane.picker.accessibilityElements as? [UIView] ?? []
        #expect(segments.count == 4)
        #expect(segments.last?.accessibilityLabel == "Messages")
        withExtendedLifetime(window) {}
    }

    /// Restored on Messages before the service: the segment is selected once it arrives, not Reader.
    @Test func aPaneRestoredOnMessagesSelectsItWhenTheServiceArrives() {
        var hasService = false
        let (pane, window) = pane { SidePaneSection.shown(messages: hasService) }
        pane.show(.messages)
        hasService = true
        pane.messagesDidArrive()
        #expect(pane.picker.sections[pane.picker.selectedIndex] == .messages)
        withExtendedLifetime(window) {}
    }

    /// The app offers Messages from the first frame (`MessagesEntry.isOffered`): the segment is
    /// there before the service, so nothing arrives under the person's eyes.
    @Test func anOfferedAppHasTheSegmentFromTheStart() {
        let wasOffered = MessagesEntry.isOffered
        defer { MessagesEntry.isOffered = wasOffered }
        MessagesEntry.isOffered = true
        #expect(SidePaneSection.shown.contains(.messages), "the app's own reading, before any service")
        #expect(SidePaneSection.shown(messages: true) == SidePaneSection.allCases)
        #expect(SidePaneSection.shown(messages: false) == [.reader, .find, .history])
        let (pane, window) = pane { SidePaneSection.shown(messages: true) }
        #expect(pane.picker.sections.contains(.messages))
        withExtendedLifetime(window) {}
    }
}
#endif
