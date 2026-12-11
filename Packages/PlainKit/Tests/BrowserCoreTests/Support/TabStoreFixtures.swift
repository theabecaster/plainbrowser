@testable import BrowserCore
import Foundation
import Synchronization

// Fixtures shared by the TabStore suites (TabStoreTests, TabStoreProfilesTests, TabSplitTests,
// SplitEntryModelTests, CloseOtherTabsTests, TabFallbackTests, PrivateLockRulesTests).

/// A clock the test moves by hand.
final class TestClock: Sendable {
    private let date = Mutex(Date(timeIntervalSinceReferenceDate: 800_000_000))
    var now: Date { date.withLock { $0 } }
    func advance(_ seconds: TimeInterval) { date.withLock { $0 += seconds } }
}

/// Records what `TabStore` hands to persistence.
final class RecordingPersistence: TabPersistence {
    private let changes = Mutex<[TabChange]>([])
    var recorded: [TabChange] { changes.withLock { $0 } }
    var lastSession: TabSession? {
        recorded.reversed().lazy.compactMap { if case .session(let s) = $0 { s } else { nil } }.first
    }
    func enqueue(_ change: TabChange) { changes.withLock { $0.append(change) } }
    func flush() async {}
}
