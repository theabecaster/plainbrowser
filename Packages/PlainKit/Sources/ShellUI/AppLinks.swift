#if canImport(UIKit)
import BrowserCore
import Foundation
import PerfSignposts
import UIKit
import WebEngine

/// Asks iOS to open a web link in the app that claims it (a universal link), and nothing else.
/// True: the app has it. False: no installed app claims it, and nothing was shown.
public protocol AppLinkOpening: AnyObject {
    func openInApp(_ url: URL) async -> Bool
}

/// `UIApplication.open` with `.universalLinksOnly`: the only way to learn whether an app claims
/// a link is to try (`canOpenURL` is deprecated in iOS 27).
final class LiveAppLinkOpener: AppLinkOpening {
    func openInApp(_ url: URL) async -> Bool {
        await UIApplication.shared.open(url, options: [.universalLinksOnly: true])
    }
}

#if DEBUG
/// `-PlainAppLinkAnswer never` (Debug builds, UI tests): the check never answers, so the
/// arrival wait's fallback can be seen.
final class SilentAppLinkOpener: AppLinkOpening {
    func openInApp(_ url: URL) async -> Bool {
        await withCheckedContinuation { (_: CheckedContinuation<Void, Never>) in }
        return false
    }
}

/// `-PlainAppLinkAnswer late` (or `late:<ms>`, e.g. `late:6000`): the check sleeps 1.5 s (or the
/// given milliseconds) and answers false, so actions taken while iOS answers can be tested.
final class LateAppLinkOpener: AppLinkOpening {
    private let delay: Duration

    init(delay: Duration = .seconds(1.5)) {
        self.delay = delay
    }

    func openInApp(_ url: URL) async -> Bool {
        try? await Task.sleep(for: delay)
        return false
    }
}
#endif

/// Links that belong to an app, for the whole process (docs/research/app-links.md): the app
/// check, the hosts handed to apps in the last minute, and the links from other apps waiting for
/// their answer, in arrival order. One per process, like `CommandInbox`: links arrive at scenes,
/// and their order and the return list span windows.
@MainActor
public final class AppLinkCenter {
    public static let shared = AppLinkCenter()

    /// Injected in tests.
    var opener: any AppLinkOpening
    #if DEBUG
    /// Injected in tests so an off-window test browser can be treated as connected.
    var isBrowserConnected: (BrowserViewController) -> Bool = AppLinkCenter.defaultIsConnected
    #endif

    private var returnList = AppLinkReturnList()
    private var queue = ArrivalQueue<UUID>()
    private var arrivals: [UUID: Arrival] = [:]
    /// The window the user is in: takes the pending links of a window that closed meanwhile.
    weak var activeBrowser: BrowserViewController?
    /// For a tab made for a link from outside: the tab that was on screen before it, shown again
    /// when an app takes the link and the tab closes. Gone with the tab (weak keys).
    private let previousTabs = NSMapTable<Tab, NSUUID>.weakToStrongObjects()

    private struct Arrival {
        let url: URL
        weak var browser: BrowserViewController?
        /// Completion policy carrying the receiving window's side-pane ticket when the link arrived,
        /// so a newer pane request skips only this arrival's pane effect (never its tab) and a late
        /// answer after timeout cannot double-open or touch the pane again (M1).
        var work: LateWork
        let door: StaticString
        /// The unloaded tab shown when the answer was late, and the window that made it.
        weak var tab: Tab?
        weak var tabBrowser: BrowserViewController?
        var isLate = false
        var timeoutTask: Task<Void, Never>?
        #if DEBUG
        /// How many times this arrival actually loaded its tab, and whether a newer pane request
        /// landed while pending so this arrival's pane effect was dropped (M2).
        var loads = 0
        var droppedPane = false
        #endif
    }

    init(opener: (any AppLinkOpening)? = nil) {
        #if DEBUG
        if opener == nil, let index = ProcessInfo.processInfo.arguments.firstIndex(of: "-PlainAppLinkAnswer"),
           let answer = ProcessInfo.processInfo.arguments.dropFirst(index + 1).first {
            switch answer {
            case "never":
                self.opener = SilentAppLinkOpener()
                return
            case "late":
                self.opener = LateAppLinkOpener()
                return
            case let value where value.hasPrefix("late:"):
                if let ms = Int(value.dropFirst(5)), ms >= 0 {
                    self.opener = LateAppLinkOpener(delay: .milliseconds(ms))
                } else {
                    self.opener = LateAppLinkOpener()
                }
                return
            default:
                break
            }
        }
        #endif
        self.opener = opener ?? LiveAppLinkOpener()
    }

    // MARK: The check

    /// Offers `url` to the app that claims it, once `scene` is in the foreground and active (iOS
    /// opens nothing for a scene that is not). A host an app took is remembered for the return
    /// window. Nothing is opened, and the answer is false, when the scene went away or
    /// `isWanted` says the link is no longer wanted by the time iOS can be asked.
    func check(
        _ url: URL, source: String, in scene: UIScene?, isLate: (() -> Bool)? = nil, isWanted: (() -> Bool)? = nil
    ) async -> Bool {
        guard await Self.whenActive(scene), isWanted?() != false else { return false }
        let signposter = Signposts.signposter
        let interval = signposter.beginInterval(Signposts.appLinkCheck, id: signposter.makeSignpostID())
        let opened = await opener.openInApp(url)
        let result = isLate?() == true ? "late" : opened ? "opened" : "web"
        signposter.endInterval(Signposts.appLinkCheck, interval, "\(source, privacy: .public) \(result, privacy: .public)")
        if opened { returnList.note(url) }
        return opened
    }

    /// The link's host went to an app in the last minute: the user sent it back ("open in
    /// browser"), so it loads in Plain with no check.
    func isReturning(_ url: URL) -> Bool {
        returnList.contains(url)
    }

    /// Waits until `scene` is active. False when it disconnected instead.
    private static func whenActive(_ scene: UIScene?) async -> Bool {
        guard let scene, scene.activationState != .foregroundActive else { return true }
        if scene.activationState == .unattached { return false }
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let wait = SceneWait(continuation)
            wait.tokens.append(NotificationCenter.default.addObserver(forName: UIScene.didActivateNotification, object: scene, queue: .main) { _ in
                MainActor.assumeIsolated { wait.finish(true) }
            })
            wait.tokens.append(NotificationCenter.default.addObserver(forName: UIScene.didDisconnectNotification, object: scene, queue: .main) { _ in
                MainActor.assumeIsolated { wait.finish(false) }
            })
        }
    }

    private final class SceneWait {
        var tokens: [any NSObjectProtocol] = []
        private var continuation: CheckedContinuation<Bool, Never>?

        init(_ continuation: CheckedContinuation<Bool, Never>) {
            self.continuation = continuation
        }

        func finish(_ active: Bool) {
            tokens.forEach(NotificationCenter.default.removeObserver)
            tokens = []
            continuation?.resume(returning: active)
            continuation = nil
        }
    }

    // MARK: Links from other apps

    /// A web link another app handed Plain: no tab until iOS says no app took it. Tabs appear in
    /// arrival order; a link with no answer after `appLinkArrivalWait` shows its tab unloaded and
    /// stops holding the links after it. The wait starts when the link arrives, so a scene that
    /// is slow to become active (or never does) holds nothing back either: its check runs when
    /// the scene is active, as a late answer.
    func arrive(_ url: URL, in browser: BrowserViewController, cause: PaneCause) {
        let id = UUID()
        let ticket = cause.ticket ?? browser.sidePaneUI.ticket()
        let door: StaticString = if case .late(_, let d) = cause { d } else { "arrival" }
        // Record the arrival synchronously at receipt (never at completion) when this arrival is
        // fresh; queued commands already bumped `pageAskedGeneration` when received (F4).
        if cause.isUser { browser.notePageAsked() }
        let timeoutTask = Task { [weak self] in
            try? await Task.sleep(for: EngineChoices.appLinkArrivalWait)
            guard !Task.isCancelled else { return }
            self?.run(self?.queue.timeOut(id) ?? [])
        }
        arrivals[id] = Arrival(url: url, browser: browser, work: LateWork(ticket: ticket), door: door, timeoutTask: timeoutTask)
        #if DEBUG
        browser.updateDebugArrivals(state: "pending", loads: 0, timedOut: false)
        #endif
        queue.add(id)
        let scene = browser.viewIfLoaded?.window?.windowScene
        Task {
            let opened = await self.check(
                url, source: LinkSource.otherApp.signpostName, in: scene, isLate: { self.arrivals[id]?.isLate == true },
                // Shown unloaded and then stopped, replaced or closed by the user: no app opens.
                isWanted: {
                    guard let arrival = self.arrivals[id] else { return false }
                    return arrival.isLate ? arrival.tab?.isHeldForApp == true : true
                }
            )
            self.run(self.queue.answer(id, opened: opened))
            // An app took it: nothing more to do for it. A link no app took stays until its
            // tab is made (it may still be waiting behind an earlier link).
            if opened {
                if var arrival = self.arrivals.removeValue(forKey: id) {
                    arrival.timeoutTask?.cancel()
                    arrival.work.cancelForAppHandoff()
                    #if DEBUG
                    arrival.browser?.updateDebugArrivals(state: "answered", loads: arrival.loads, timedOut: arrival.isLate)
                    #endif
                }
            }
        }
    }

    #if DEBUG
    /// Forces every pending arrival past its wait immediately (used by tests to avoid sleeps).
    func timeOutPendingArrivals() {
        for id in Array(arrivals.keys) {
            arrivals[id]?.timeoutTask?.cancel()
            arrivals[id]?.timeoutTask = nil
            run(queue.timeOut(id))
        }
    }
    #endif

    private func run(_ actions: [ArrivalQueue<UUID>.Action]) {
        for action in actions {
            switch action {
            case .show(let id):
                guard var arrival = arrivals.removeValue(forKey: id) else { continue }
                arrival.timeoutTask?.cancel()
                guard let browser = browser(for: arrival) else { continue }
                let url = arrival.url
                let ticket = arrival.work.ticket
                let door = arrival.door
                let applied: Bool
                if browser === arrival.browser {
                    applied = browser.sidePaneUI.finish(work: &arrival.work, door: door, content: {
                        _ = browser.showArrivalContent(url, offersRedirects: true, countsAsPageAsk: false)
                    }, pane: {
                        browser.givePageItsRoom(for: .outside, cause: .late(ticket, door: door))
                    })
                } else {
                    arrival.work.cancelForAppHandoff()
                    browser.dropStalePaneIntent(door: "arrival.otherWindow")
                    _ = browser.showArrivalContent(url, offersRedirects: true, countsAsPageAsk: false)
                    applied = false
                }
                #if DEBUG
                arrival.droppedPane = !applied
                arrival.loads += 1
                browser.updateDebugArrivals(
                    state: "answered", loads: arrival.loads, timedOut: arrival.isLate, droppedPane: arrival.droppedPane
                )
                #else
                _ = applied
                #endif
            case .showUnloaded(let id):
                guard var arrival = arrivals[id], let browser = browser(for: arrival) else {
                    arrivals[id] = nil
                    continue
                }
                let url = arrival.url
                let ticket = arrival.work.ticket
                let door = arrival.door
                var heldTab: Tab?
                let applied: Bool
                if browser === arrival.browser {
                    applied = browser.sidePaneUI.timeOut(work: &arrival.work, door: door, content: {
                        let tab = browser.arrivalTabContent(countsAsPageAsk: false)
                        tab.holdForApp(url)
                        heldTab = tab
                    }, pane: {
                        browser.givePageItsRoom(for: .outside, cause: .late(ticket, door: door))
                    })
                } else {
                    // Fallback window: drop pane effect with signpost, still open held tab content.
                    _ = arrival.work.timeOut(gate: IntentGate(), content: {
                        let tab = browser.arrivalTabContent(countsAsPageAsk: false)
                        tab.holdForApp(url)
                        heldTab = tab
                    }, pane: {
                        browser.dropStalePaneIntent(door: "arrival.otherWindow")
                    }, door: "arrival.otherWindow", onStale: { _ in
                        browser.dropStalePaneIntent(door: "arrival.otherWindow")
                    })
                    applied = false
                }
                #if DEBUG
                arrival.droppedPane = !applied
                #else
                _ = applied
                #endif
                arrival.tab = heldTab
                arrival.tabBrowser = browser
                arrival.isLate = true
                arrivals[id] = arrival
                #if DEBUG
                browser.updateDebugArrivals(
                    state: "timedout", loads: arrival.loads, timedOut: true, droppedPane: arrival.droppedPane
                )
                #endif
            case .load(let id):
                guard var arrival = arrivals.removeValue(forKey: id) else { continue }
                arrival.timeoutTask?.cancel()
                guard let tab = arrival.tab else { continue }
                let url = arrival.url
                let made = arrival.tabBrowser
                let fallback = browser(for: arrival)
                var reportBrowser: BrowserViewController?
                var didLoad = false
                arrival.work.finishLateAnswer {
                    if let made, isConnected(made) {
                        reportBrowser = made
                        let outcome = tab.resolveAppHold(opened: false)
                        if outcome == .loaded { didLoad = true }
                    } else if tab.isHeldForApp, let browser = fallback {
                        // The window that showed the unloaded tab closed: the link, still waited
                        // for, loads in the window the user is in without changing its pane.
                        reportBrowser = browser
                        tab.endAppHandoff()
                        browser.dropStalePaneIntent(door: "arrival.otherWindow")
                        _ = browser.showArrivalContent(url, offersRedirects: true, countsAsPageAsk: false)
                        didLoad = true
                    }
                }
                #if DEBUG
                if didLoad { arrival.loads += 1 }
                (reportBrowser ?? made ?? arrival.browser)?.updateDebugArrivals(
                    state: "answered", loads: arrival.loads, timedOut: arrival.isLate, droppedPane: arrival.droppedPane
                )
                #else
                _ = (reportBrowser, didLoad)
                #endif
            case .close(let id):
                guard var arrival = arrivals.removeValue(forKey: id) else { continue }
                arrival.timeoutTask?.cancel()
                guard let tab = arrival.tab else { continue }
                let made = arrival.tabBrowser
                arrival.work.finishLateAnswer {
                    guard tab.resolveAppHold(opened: true) == .closes else { return }
                    // The window that made the tab closes it.
                    made?.closeTabTakenByApp(tab)
                }
                #if DEBUG
                (made ?? arrival.browser)?.updateDebugArrivals(
                    state: "answered", loads: arrival.loads, timedOut: arrival.isLate, droppedPane: arrival.droppedPane
                )
                #endif
            }
        }
    }

    /// The window the link came to, or the one the user is in when that window closed meanwhile
    /// (a closed scene keeps its views, so the scene itself is asked). Nil with no window left:
    /// the link is dropped, as a link to an app with no scene is.
    private func browser(for arrival: Arrival) -> BrowserViewController? {
        [arrival.browser, activeBrowser].compactMap { $0 }.first(where: isConnected)
    }

    private static func defaultIsConnected(_ browser: BrowserViewController) -> Bool {
        guard let scene = browser.viewIfLoaded?.window?.windowScene else { return false }
        return scene.activationState != .unattached
    }

    private func isConnected(_ browser: BrowserViewController) -> Bool {
        #if DEBUG
        isBrowserConnected(browser)
        #else
        Self.defaultIsConnected(browser)
        #endif
    }

    // MARK: The tab before

    func notePrevious(_ previous: TabID?, for tab: Tab) {
        guard let previous, previous != tab.id else { return previousTabs.removeObject(forKey: tab) }
        previousTabs.setObject(previous as NSUUID, forKey: tab)
    }

    func takePrevious(for tab: Tab) -> TabID? {
        defer { previousTabs.removeObject(forKey: tab) }
        return previousTabs.object(forKey: tab) as UUID?
    }
}
#endif
