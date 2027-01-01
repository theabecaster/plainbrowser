#if canImport(UIKit)
import BrowserCore
import Foundation
@testable import ShellUI
import Storage
import Synchronization
import Testing
import UIKit
@testable import WebEngine

/// A typed address that can't be found, with the network going while Plain reads the history.
@MainActor
struct AddressCorrectionOfflineTests {
    private final class Lookups: Sendable {
        let asked = Mutex<[[String]]>([])
    }

    @Test(arguments: [true, false])
    func namesAreLookedUpOnlyOnline(staysOnline: Bool) async throws {
        let database = try AppDatabase.inMemory()
        let stores = AppStores(database: { database }, profileData: ProfileDataLocation(directory: nil))
        let session = BrowserSession(database: { database }, stores: stores, tabStates: nil)
        let data = LiveAddressBarData()
        let browser = BrowserViewController(
            session: session, data: data, sheets: FeatureSheets(addressBar: data), launch: .search, onLaunchReady: {}
        )
        let corrections = browser.engineUI.corrections
        let lookups = Lookups()
        corrections.lookUp = { hosts in
            lookups.asked.withLock { $0.append(hosts) }
            return []
        }
        let tab = session.pool.makeTab()
        let typed = try #require(URL(string: "https://example.clm/"))
        browser.noteAddressLoad(typed, typed: "example.clm", in: tab)
        tab.loadError = LoadError(NSError(
            domain: NSURLErrorDomain, code: NSURLErrorCannotFindHost, userInfo: [NSURLErrorFailingURLErrorKey: typed]
        ))
        tab.loadFailures += 1
        browser.followTypedAddress(of: tab, from: nil, to: TabSnapshot(tab))
        let check = try #require(corrections.checks[tab.id], "nothing is checked")
        // The check has only been queued: the network goes before it has read anything.
        session.pool.systemAccess.forcesOffline = !staysOnline
        await check.value

        #expect(lookups.asked.withLock { $0.count } == (staysOnline ? 1 : 0))
        #expect(corrections.checks[tab.id] == nil)
        #expect((corrections.offline?.tab == tab.id) == !staysOnline, "loads again once back online")
    }
}
#endif
