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
    /// when an app takes the link and the tab closes.
    private var previousTabs: [TabID: TabID] = [:]

    private struct Arrival {
        let url: URL
        weak var browser: BrowserViewController?
        /// The unloaded tab shown when the answer was late.
        weak var tab: Tab?
        var isLate = false
    }

    init(opener: (any AppLinkOpening)? = nil) {
        #if DEBUG
        if opener == nil, let index = ProcessInfo.processInfo.arguments.firstIndex(of: "-PlainAppLinkAnswer"),
           ProcessInfo.processInfo.arguments.dropFirst(index + 1).first == "never" {
            self.opener = SilentAppLinkOpener()
            return
        }
        #endif
        self.opener = opener ?? LiveAppLinkOpener()
    }

    // MARK: The check

    /// Offers `url` to the app that claims it, once `scene` is in the foreground and active (iOS
    /// opens nothing for a scene that is not). A host an app took is remembered for the return
    /// window.
    func check(_ url: URL, source: String, in scene: UIScene?, isLate: (() -> Bool)? = nil) async -> Bool {
        await Self.whenActive(scene)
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

    private static func whenActive(_ scene: UIScene?) async {
        guard let scene, scene.activationState != .foregroundActive, scene.activationState != .unattached else { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let wait = SceneWait(continuation)
            // A scene that goes away ends the wait too; the check then answers false.
            for name in [UIScene.didActivateNotification, UIScene.didDisconnectNotification] {
                wait.tokens.append(NotificationCenter.default.addObserver(forName: name, object: scene, queue: .main) { _ in
                    MainActor.assumeIsolated { wait.finish() }
                })
            }
        }
    }

    private final class SceneWait {
        var tokens: [any NSObjectProtocol] = []
        private var continuation: CheckedContinuation<Void, Never>?

        init(_ continuation: CheckedContinuation<Void, Never>) {
            self.continuation = continuation
        }

        func finish() {
            tokens.forEach(NotificationCenter.default.removeObserver)
            tokens = []
            continuation?.resume()
            continuation = nil
        }
    }

    // MARK: Links from other apps

    /// A web link another app handed Plain: no tab until iOS says no app took it. Tabs appear in
    /// arrival order; a check with no answer after `appLinkArrivalWait` shows its tab unloaded.
    func arrive(_ url: URL, in browser: BrowserViewController) {
        let id = UUID()
        arrivals[id] = Arrival(url: url, browser: browser)
        queue.add(id)
        let scene = browser.viewIfLoaded?.window?.windowScene
        Task {
            await Self.whenActive(scene)
            // The wait starts with the check, not with the link: a cold launch's scene takes its
            // time to become active.
            Task {
                try? await Task.sleep(for: EngineChoices.appLinkArrivalWait)
                self.run(self.queue.timeOut(id))
            }
            let opened = await self.check(url, source: LinkSource.otherApp.signpostName, in: scene) { self.arrivals[id]?.isLate == true }
            self.run(self.queue.answer(id, opened: opened))
            self.arrivals[id] = nil
        }
    }

    private func run(_ actions: [ArrivalQueue<UUID>.Action]) {
        for action in actions {
            switch action {
            case .show(let id):
                guard let arrival = arrivals[id], let browser = browser(for: arrival) else { continue }
                browser.showArrival(arrival.url, offersRedirects: true)
            case .showUnloaded(let id):
                guard let arrival = arrivals[id], let browser = browser(for: arrival) else { continue }
                let tab = browser.arrivalTab()
                tab.holdForApp(arrival.url)
                arrivals[id]?.tab = tab
                arrivals[id]?.isLate = true
            case .load(let id):
                arrivals[id]?.tab?.resolveAppHold(opened: false)
            case .close(let id):
                guard let arrival = arrivals[id], let tab = arrival.tab, tab.resolveAppHold(opened: true) == .closes else { continue }
                browser(for: arrival)?.closeTabTakenByApp(tab)
            }
        }
    }

    /// The window the link came to, or the one the user is in when that window closed meanwhile.
    private func browser(for arrival: Arrival) -> BrowserViewController? {
        if let browser = arrival.browser, browser.viewIfLoaded?.window != nil { return browser }
        return activeBrowser
    }

    // MARK: The tab before

    func notePrevious(_ previous: TabID?, for tab: TabID) {
        // Entries of tabs that loaded their page are never read again; a handful is the most that
        // can be waiting at once.
        if previousTabs.count >= 8 { previousTabs.removeAll() }
        previousTabs[tab] = previous == tab ? nil : previous
    }

    func takePrevious(for tab: TabID) -> TabID? {
        previousTabs.removeValue(forKey: tab)
    }
}
#endif
