@testable import BrowserCore
import Foundation
import Testing

/// What `TabStore.closeTabs` costs on large batches (perf-tab-close lane): closing 200 of 500
/// tabs (including the active tab), Close Other Tabs on 500 tabs, and closing 500 of 1,000 tabs.
/// Prints `COST` medians in milliseconds for before/after comparison.
@MainActor
@Suite(.serialized) struct TabCloseCostTests {
    private static func milliseconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
    }

    private static func report(_ name: String, _ count: Int, _ values: [Double]) -> Double {
        let sorted = values.sorted()
        let median = sorted[sorted.count / 2]
        print("COST \(name) n=\(count) ms=\(String(format: "%.3f", median))")
        return median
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
        let median500x200 = Self.report("tabStore.close500x200", 500, close500x200)
        // Before O(N) batch removal: ~11.2 ms; after: ~1.2 ms in Debug.
        #expect(median500x200 < 20, "batch close of 200/500 tabs regressed: \(median500x200) ms")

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
        let medianOthers500 = Self.report("tabStore.closeOthers500", 500, closeOthers500)
        // Before O(N) batch removal: ~25.8 ms; after: ~1.9 ms in Debug.
        #expect(medianOthers500 < 25, "Close Other Tabs on 500 tabs regressed: \(medianOthers500) ms")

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
        let median1000x500 = Self.report("tabStore.close1000x500", 1000, close1000x500)
        // Before O(N) batch removal: ~51.1 ms (quadratic); after: ~2.6 ms (linear) in Debug.
        #expect(median1000x500 < 25, "batch close of 500/1000 tabs regressed to quadratic: \(median1000x500) ms")
    }
}
