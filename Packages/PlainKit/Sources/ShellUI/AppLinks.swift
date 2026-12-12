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
        /// The receiving window's intent ticket when the link arrived, so a newer user request in
        /// that window drops the arrival quietly when iOS answers or the wait times out.
        var ticket: IntentGate.Ticket?
        /// The unloaded tab shown when the answer was late, and the window that made it.
        weak var tab: Tab?
        weak var tabBrowser: BrowserViewController?
        var isLate = false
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
    func arrive(_ url: URL, in browser: BrowserViewController) {
        let id = UUID()
        arrivals[id] = Arrival(url: url, browser: browser, ticket: browser.sidePaneUI.intents.ticket())
        queue.add(id)
        let scene = browser.viewIfLoaded?.window?.windowScene
        Task {
            try? await Task.sleep(for: EngineChoices.appLinkArrivalWait)
            self.run(self.queue.timeOut(id))
        }
        Task {
            let opened = await self.check(
                url, source: LinkSource.otherApp.signpostName, in: scene, isLate: { self.arrivals[id]?.isLate == true },
                // Shown unloaded and then stopped, replaced or closed by the user, or superseded
                // by a newer request in the receiving window: no app opens.
                isWanted: {
                    guard let arrival = self.arrivals[id] else { return false }
                    if arrival.isLate { return arrival.tab?.isHeldForApp == true }
                    if let browser = self.browser(for: arrival), browser === arrival.browser,
                       let ticket = arrival.ticket, !browser.sidePaneUI.intents.isCurrent(ticket) {
                        return false
                    }
                    return true
                }
            )
            self.run(self.queue.answer(id, opened: opened))
            // An app took it: nothing more to do for it. A link no app took stays until its
            // tab is made (it may still be waiting behind an earlier link).
            if opened { self.arrivals[id] = nil }
        }
    }

    private func run(_ actions: [ArrivalQueue<UUID>.Action]) {
        for action in actions {
            switch action {
            case .show(let id):
                guard let arrival = arrivals.removeValue(forKey: id), let browser = browser(for: arrival) else { continue }
                if browser === arrival.browser, let ticket = arrival.ticket {
                    guard browser.sidePaneUI.intents.isCurrent(ticket) else {
                        Signposts.signposter.emitEvent(Signposts.staleIntentDropped, "arrival")
                        continue
                    }
                    browser.showArrival(arrival.url, offersRedirects: true)
                    advanceQueuedArrivalTickets(in: browser, from: ticket)
                } else {
                    browser.showArrival(arrival.url, offersRedirects: true)
                }
            case .showUnloaded(let id):
                guard let arrival = arrivals[id], let browser = browser(for: arrival) else {
                    arrivals[id] = nil
                    continue
                }
                if browser === arrival.browser, let ticket = arrival.ticket {
                    guard browser.sidePaneUI.intents.isCurrent(ticket) else {
                        arrivals[id] = nil
                        Signposts.signposter.emitEvent(Signposts.staleIntentDropped, "arrival")
                        continue
                    }
                    let tab = browser.arrivalTab()
                    advanceQueuedArrivalTickets(in: browser, from: ticket)
                    tab.holdForApp(arrival.url)
                    arrivals[id]?.tab = tab
                    arrivals[id]?.tabBrowser = browser
                    arrivals[id]?.isLate = true
                } else {
                    let tab = browser.arrivalTab()
                    tab.holdForApp(arrival.url)
                    arrivals[id]?.tab = tab
                    arrivals[id]?.tabBrowser = browser
                    arrivals[id]?.isLate = true
                }
            case .load(let id):
                guard let arrival = arrivals.removeValue(forKey: id), let tab = arrival.tab else { continue }
                if let made = arrival.tabBrowser, isConnected(made) {
                    tab.resolveAppHold(opened: false)
                } else if tab.isHeldForApp, let browser = browser(for: arrival) {
                    // The window that showed the unloaded tab closed: the link, still waited
                    // for, loads in the window the user is in.
                    tab.endAppHandoff()
                    browser.showArrival(arrival.url, offersRedirects: true)
                }
            case .close(let id):
                guard let arrival = arrivals.removeValue(forKey: id), let tab = arrival.tab,
                      tab.resolveAppHold(opened: true) == .closes else { continue }
                // The window that made the tab closes it.
                arrival.tabBrowser?.closeTabTakenByApp(tab)
            }
        }
    }

    /// An arrival that just opened in `browser` bumped the window's intent gate through
    /// `givePageItsRoom`/`show`: other arrivals already queued for the same window at the same
    /// ticket (with no intervening user request) keep up so back-to-back external links still open
    /// in arrival order, while any earlier in-window deferred work stays stale.
    private func advanceQueuedArrivalTickets(in browser: BrowserViewController, from previous: IntentGate.Ticket) {
        let current = browser.sidePaneUI.intents.ticket()
        for id in Array(arrivals.keys) where arrivals[id]?.browser === browser && arrivals[id]?.ticket == previous {
            arrivals[id]?.ticket = current
        }
    }

    /// The window the link came to, or the one the user is in when that window closed meanwhile
    /// (a closed scene keeps its views, so the scene itself is asked). Nil with no window left:
    /// the link is dropped, as a link to an app with no scene is.
    private func browser(for arrival: Arrival) -> BrowserViewController? {
        [arrival.browser, activeBrowser].compactMap { $0 }.first(where: isConnected)
    }

    private func isConnected(_ browser: BrowserViewController) -> Bool {
        guard let scene = browser.viewIfLoaded?.window?.windowScene else { return false }
        return scene.activationState != .unattached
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
