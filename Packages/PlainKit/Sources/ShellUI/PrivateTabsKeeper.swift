#if canImport(UIKit)
import BrowserCore
import Foundation
import PerfSignposts
import Storage
import UIKit
import WebEngine

/// Keeps the private tabs for the next launch (docs/decisions.md, "Private tabs come back,
/// locked"): each private tab with a page, its title and its back/forward history, in
/// `PrivateTabsStore`'s file (complete file protection). Nothing of the sites' data is kept: the
/// private website data store stays in memory, so pages come back signed out. No thumbnail is
/// kept either. The app's launch is still regular; the tabs come back behind the lock.
///
/// The file is read once, after the regular session is in (off its critical path), and is never
/// written before it was read, so a launch while the device is locked (the file unreadable) never
/// writes over it: it is read again once protected data is available.
final class PrivateTabsKeeper {
    private enum ReadState { case unread, reading, read, waitingForUnlock }

    private let database: DatabaseProvider
    private var readState = ReadState.unread
    /// Something changed before the file was read: write once it is.
    private var changedBeforeRead = false
    /// The save `scheduleSave` holds back a moment (AppTabsLoadTests wait on it).
    private(set) var pendingSave: Task<Void, Never>?
    /// The last write handed to the store: each write waits for the one before, so an older
    /// snapshot never lands after a newer one.
    private(set) var lastWrite: Task<Void, Never>?
    /// Saved state of restored tabs that have no engine tab yet: taken when one is made.
    private var restorations: [TabID: TabRestorationState] = [:]
    private var unlockObserver: (any NSObjectProtocol)?

    /// The windows' private tabs with a page, in order, with their history now. Set by `AppTabs`.
    var snapshot: (_ savedState: (TabID) -> Data?) -> [SavedPrivateWindow] = { _ in [] }
    /// Puts saved windows' tabs in the store. Set by `AppTabs`.
    var restore: ([SavedPrivateWindow]) -> Void = { _ in }

    init(database: @escaping DatabaseProvider) {
        self.database = database
    }

    /// The read `load` started, for a caller that waits for it (tests).
    private(set) var reading: Task<Void, Never>?

    /// Reads the saved private tabs once (later calls do nothing) and gives them to `restore`.
    func load() {
        guard readState == .unread else { return }
        readState = .reading
        readGeneration += 1
        let generation = readGeneration
        isReadInFlight = true
        reading = Task { [weak self, database] in
            defer { self?.readEnded(generation) }
            guard let store = await database()?.privateTabs else { return }
            let result = await store.read()
            self?.didRead(result)
        }
    }

    private func didRead(_ result: PrivateTabsStore.ReadResult) {
        switch result {
        case .unavailable:
            readState = .waitingForUnlock
            if unlockObserver == nil {
                unlockObserver = NotificationCenter.default.addObserver(
                    forName: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil, queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated { self?.readAgainAfterUnlock() }
                }
            }
            // The device may have unlocked between the read and the observer: read again now.
            if UIApplication.shared.isProtectedDataAvailable { readAgainAfterUnlock() }
        case .windows(let windows):
            readState = .read
            if let unlockObserver { NotificationCenter.default.removeObserver(unlockObserver) }
            unlockObserver = nil
            Signposts.signposter.emitEvent(Signposts.privateLock, "restored \(windows.reduce(0) { $0 + $1.tabs.count })")
            for window in windows {
                for tab in window.tabs {
                    restorations[tab.id] = TabRestorationState(
                        url: tab.url, title: tab.title ?? "", interactionState: tab.interactionState, sessionStorage: nil
                    )
                }
            }
            if !windows.isEmpty { restore(windows) }
            if changedBeforeRead {
                changedBeforeRead = false
                scheduleSave()
            }
        }
    }

    private func readAgainAfterUnlock() {
        guard readState == .waitingForUnlock else { return }
        readState = .unread
        load()
    }

    /// A restored tab no window has made its engine tab for yet (`takeRestoration` not called).
    func holdsRestoration(for id: TabID) -> Bool {
        restorations[id] != nil
    }

    /// The saved state of a restored tab, once: its engine tab is being made now.
    func takeRestoration(for id: TabID) -> TabRestorationState? {
        restorations.removeValue(forKey: id)
    }

    /// A private tab changed (opened, closed, moved, or its page): written a moment later, so a
    /// burst of changes writes once.
    func scheduleSave() {
        guard readState == .read else {
            changedBeforeRead = true
            return
        }
        pendingSave?.cancel()
        pendingSave = Task { [weak self] in
            try? await Task.sleep(for: FixedChoices.privateTabsSaveDelay)
            guard !Task.isCancelled else { return }
            await self?.saveNow()
        }
    }

    /// The saves waiting for the read `load` started (`saveNow`), resumed when it ends.
    private var readWaiters: [WaitOnce] = []
    /// A save is waiting for the file's first read (`saveNow`; AppTabsLoadTests).
    var isSaveWaitingForRead: Bool { !readWaiters.isEmpty }
    /// Called each time `isSaveWaitingForRead` may have changed: AppTabsLoadTests wait on it,
    /// never on a time.
    var onReadWaitersChange: () -> Void = {}

    /// A read is going (`load`); a newer one started by an unlock counts as the same.
    private var isReadInFlight = false
    private var readGeneration = 0

    private func readEnded(_ generation: Int) {
        if generation == readGeneration { isReadInFlight = false }
        let waiting = readWaiters
        readWaiters = []
        for waiter in waiting { waiter.resume() }
        onReadWaitersChange()
    }

    /// Writes now (the app is going to the background, or the delay passed). While the file's
    /// first read is still going (the app left during launch), waits for it, then writes, so a
    /// private tab opened meanwhile is in the file before the app is suspended. A caller whose
    /// task is cancelled (its background time ran out) stops waiting, for the read or the write;
    /// after a read the read schedules the write itself.
    func saveNow() async {
        // A read that found the file locked starts another once protected data is available: the
        // save waits for that one too.
        while readState == .reading, isReadInFlight, !Task.isCancelled {
            let waiter = WaitOnce()
            readWaiters.append(waiter)
            onReadWaitersChange()
            await withTaskCancellationHandler {
                await withCheckedContinuation { waiter.set($0) }
            } onCancel: {
                waiter.resume()
            }
            readWaiters.removeAll { $0 === waiter }
            onReadWaitersChange()
        }
        guard readState == .read, !Task.isCancelled else { return }
        pendingSave?.cancel()
        pendingSave = nil
        // Restored tabs never shown keep the history they came back with.
        let windows = snapshot { [restorations] id in restorations[id]?.interactionState }
        // Tabs gone from the store need no saved state any more.
        let open = Set(windows.flatMap { $0.tabs.map(\.id) })
        restorations = restorations.filter { open.contains($0.key) }
        let previous = lastWrite
        let write = Task { [database] in
            await previous?.value
            guard let store = await database()?.privateTabs else { return }
            // A write that fails (the device locked meanwhile) is tried again with the next
            // change or the next time the app leaves.
            await store.write(windows)
        }
        lastWrite = write
        // A save whose background time runs out stops waiting; the write goes on.
        await waitUnlessCancelled { await write.value }
    }
}
#endif
