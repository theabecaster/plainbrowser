@testable import BrowserCore
import Foundation
import Testing

/// What `TabStore.closeTabs` costs on large batches (perf-tab-close lane): closing 200 of 500
/// tabs (including the active tab), Close Other Tabs on 500 tabs, closing 200 of 500 tabs with an
/// unseated parked split present, and closing 500 of 1,000 tabs. Prints `COST` medians in
/// milliseconds (Debug builds, matching `WindowReadCostTests` and `MessagesAdapterCostTests`).
@MainActor
@Suite(.serialized) struct TabCloseCostTests {
    private static func milliseconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
    }

    private static func report(_ name: String, _ count: Int, _ values: [Double]) {
        let sorted = values.sorted()
        let median = sorted[sorted.count / 2]
        print("COST \(name) n=\(count) ms=\(String(format: "%.3f", median))")
    }

    private static func makeLoadedStore(tabCount: Int) -> (TabStore, WindowID, [TabID]) {
        let clock = TestClock()
        let store = TabStore(session: .empty, persistence: nil, now: { clock.now })
        let windowID = store.windows[0].id
        var ids: [TabID] = []
        ids.reserveCapacity(tabCount)
        for i in 0..<tabCount {
            let url = URL(string: "https://tab-\(i).example/page")!
            ids.append(store.open(url, in: windowID, inBackground: i > 0))
        }
        return (store, windowID, ids)
    }

    @Test func batchCloseScaling() {
        var close500x200: [Double] = []
        for _ in 0..<7 {
            let (store, windowID, ids) = Self.makeLoadedStore(tabCount: 500)
            let batch = Array(ids.prefix(200))
            let start = ContinuousClock.now
            store.close(batch)
            close500x200.append(Self.milliseconds(ContinuousClock.now - start))
            #expect(store.windows[0].tabIDs.count == 300)
            #expect(store.selectedTabID(in: windowID) == ids[200])
            #expect(store.recentlyClosed.last?.tabs.count == 200)
        }
        Self.report("tabStore.close500x200", 500, close500x200)

        var closeOthers500: [Double] = []
        for _ in 0..<7 {
            let (store, windowID, ids) = Self.makeLoadedStore(tabCount: 500)
            let keep = ids[250]
            store.select(keep)
            let start = ContinuousClock.now
            let closed = store.closeOtherTabs(keeping: keep)
            closeOthers500.append(Self.milliseconds(ContinuousClock.now - start))
            #expect(closed.count == 499)
            #expect(store.windows[0].tabIDs == [keep])
            #expect(store.selectedTabID(in: windowID) == keep)
        }
        Self.report("tabStore.closeOthers500", 500, closeOthers500)

        // An unseated parked split (a tab moved between its halves; a background child no longer
        // goes there, W6 of the bug audit) must not disable the O(N) batch path when other tabs
        // close.
        var closeUnseated500: [Double] = []
        for _ in 0..<7 {
            let (store, windowID, ids) = Self.makeLoadedStore(tabCount: 500)
            store.select(ids[498])
            store.split(windowID, showing: ids[499])
            let child = store.open(URL(string: "https://child.example/")!, in: windowID, opener: ids[498], inBackground: true)
            store.move(child, to: 499)
            store.select(ids[0])
            let i1 = store.windows[0].tabIDs.firstIndex(of: ids[498])
            let i2 = store.windows[0].tabIDs.firstIndex(of: ids[499])
            #expect(i1 != nil && i2 != nil && i2 != i1! + 1, "parked split must remain unseated")
            let batch = Array(ids.prefix(200))
            let start = ContinuousClock.now
            store.close(batch)
            closeUnseated500.append(Self.milliseconds(ContinuousClock.now - start))
            #expect(store.windows[0].tabIDs.count == 301)
            #expect(store.selectedTabID(in: windowID) == ids[200])
        }
        Self.report("tabStore.closeWithUnseatedSplit500", 501, closeUnseated500)

        var close1000x500: [Double] = []
        for _ in 0..<5 {
            let (store, windowID, ids) = Self.makeLoadedStore(tabCount: 1000)
            let batch = Array(ids.prefix(500))
            let start = ContinuousClock.now
            store.close(batch)
            close1000x500.append(Self.milliseconds(ContinuousClock.now - start))
            #expect(store.windows[0].tabIDs.count == 500)
            #expect(store.selectedTabID(in: windowID) == ids[500])
        }
        Self.report("tabStore.close1000x500", 1000, close1000x500)
    }
}
