#if canImport(UIKit)
import BrowserCore
import Foundation
@testable import ShellUI
import Testing

/// Reader and Summarize Page read nothing from a page a parent's Screen Time limit covers.
@MainActor
struct PageContentGateTests {
    /// The pool, stubbed: these tabs are covered.
    struct StubPool: ScreenTimeStatus {
        var blocked: Set<TabID>
        func isBlockedByScreenTime(_ id: TabID) -> Bool { blocked.contains(id) }
    }

    @Test func aCoveredPageIsNotRead() {
        let covered = TabID()
        let open = TabID()
        let pool = StubPool(blocked: [covered])
        #expect(!PageContentGate.mayRead(covered, status: pool), "Screen Time covers it: no Reader, no summary")
        #expect(PageContentGate.mayRead(open, status: pool))
    }

    @Test func theLimitLiftedReadsAgain() {
        let id = TabID()
        var pool = StubPool(blocked: [id])
        #expect(!PageContentGate.mayRead(id, status: pool))
        pool.blocked = []
        #expect(PageContentGate.mayRead(id, status: pool))
    }
}
#endif
