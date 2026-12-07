#if canImport(UIKit)
import BrowserCore
import os
import PerfSignposts
import Storage
import UIKit
import WebKit

/// Keeps a website data store's session cookies (cookies with no expiry, which most sign-ins
/// use, App Store Connect's among them) across the end of WebKit's network process, which holds
/// them in memory only: iOS ending Plain in the background, or the network process alone being
/// ended while Plain is suspended. Without this the user comes back signed out
/// (docs/decisions.md, "Logins survive the app being ended").
///
/// - **Save:** when the app goes to the background, the store's session cookies are written to
///   the store's `SessionCookieVault` (off the main thread, file protection, no backup).
/// - **Marker:** a session cookie of Plain's own on a reserved name (`.invalid`, which never
///   resolves, so it is never sent anywhere) shows whether the network process still has the
///   session cookies: it goes with them when the process ends.
/// - **Restore:** at launch and on every return from the background, when the marker is missing,
///   the saved cookies are put back before any page of the store loads (`ready`; the pool holds
///   its loads until then). A cookie the site set since is never replaced.
///
/// Private tabs' stores never get a keeper: nothing of theirs is ever written.
@MainActor
public final class SessionCookieKeeper {
    /// The marker's site. `.invalid` is reserved (RFC 2606): no request ever goes there.
    nonisolated static let markerURL = URL(string: "https://session.plain.invalid/")!
    nonisolated static let markerName = "plain-session"

    private let cookies: WKHTTPCookieStore
    private let vault: SessionCookieVault
    private let isProtectedDataAvailable: () -> Bool
    private var observers: [any NSObjectProtocol] = []
    /// The check and restore under way; nil once settled. The pool's loads wait for it.
    public private(set) var ready: Task<Void, Never>?
    /// Set once a restore has run this launch: a save before it would write over the saved
    /// cookies with none (the device stayed locked since launch).
    private var hasChecked = false
    /// Restores run, and cookies put back (tests and the log).
    public private(set) var restores = 0
    public private(set) var restoredCookies = 0

    static let logger = Logger(subsystem: Signposts.subsystem, category: "sessionCookies")

    /// `observesApp`: save on entering the background and check on returning (the app's
    /// keepers); tests drive `save()` and `check()` themselves.
    public init(
        store: WKWebsiteDataStore, vault: SessionCookieVault, observesApp: Bool = true,
        isProtectedDataAvailable: @escaping () -> Bool = { UIApplication.shared.isProtectedDataAvailable }
    ) {
        cookies = store.httpCookieStore
        self.vault = vault
        self.isProtectedDataAvailable = isProtectedDataAvailable
        if observesApp {
            let center = NotificationCenter.default
            let observe: (Notification.Name, @escaping @MainActor (SessionCookieKeeper) -> Void) -> any NSObjectProtocol = { name, act in
                center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { if let self { act(self) } }
                }
            }
            observers = [
                observe(UIApplication.didEnterBackgroundNotification) { keeper in
                    Task { await keeper.saveInBackground() }
                },
                observe(UIApplication.willEnterForegroundNotification) { $0.check() },
                // A launch while the device was locked could not read the file: now it can.
                observe(UIApplication.protectedDataDidBecomeAvailableNotification) { keeper in
                    if !keeper.hasChecked { keeper.check() }
                },
            ]
        }
        check()
    }

    isolated deinit {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
    }

    /// Whether the pool must wait before loading a page in this store.
    public var isHolding: Bool { ready != nil }

    /// Starts a check (and a restore when the marker is gone), unless one is under way. Returns
    /// once it has settled; loads wait on `ready` meanwhile.
    @discardableResult
    public func check() -> Task<Void, Never> {
        if let ready { return ready }
        let task = Task { [weak self] in
            guard let self else { return }
            await self.checkNow()
            self.ready = nil
        }
        ready = task
        return task
    }

    private func checkNow() async {
        let signposter = Signposts.signposter
        let interval = signposter.beginInterval(Signposts.sessionCookiesCheck)
        defer { signposter.endInterval(Signposts.sessionCookiesCheck, interval) }
        // Locked (a launch in the background): the file can't be read yet. Loads go ahead
        // without the saved cookies; `protectedDataDidBecomeAvailable` checks again.
        guard isProtectedDataAvailable() else { return }
        let marker = await cookies.cookies(for: Self.markerURL)
        guard !marker.contains(where: { $0.name == Self.markerName }) else {
            hasChecked = true
            return
        }
        let read = await vault.read()
        guard case .cookies(let saved) = read else { return }
        hasChecked = true
        await restore(saved)
        if let marker = Self.makeMarker() { await cookies.setCookie(marker) }
    }

    /// Puts back the saved cookies the store does not have.
    private func restore(_ saved: [SavedCookie]) async {
        guard !saved.isEmpty else { return }
        let start = ContinuousClock.now
        // The network process just started: only cookies a page set since are here.
        let present = Set(await cookies.allCookies().map { "\($0.name)\u{1}\($0.domain)\u{1}\($0.path)" })
        let missing = saved.filter { !present.contains($0.key) }.compactMap(\.cookie)
        await withTaskGroup(of: Void.self) { group in
            for cookie in missing {
                group.addTask { @MainActor in await self.cookies.setCookie(cookie) }
            }
        }
        restores += 1
        restoredCookies += missing.count
        let took = ContinuousClock.now - start
        let ms = Double(took.components.seconds) * 1000 + Double(took.components.attoseconds) / 1e15
        Self.logger.notice("restored \(missing.count) session cookies of \(saved.count) in \(ms, format: .fixed(precision: 1)) ms")
    }

    /// Saves the session cookies inside a background task, so the write ends before iOS
    /// suspends the app.
    private func saveInBackground() async {
        let background = BackgroundWork.begin("Plain.saveSessionCookies")
        defer { background?.end() }
        await save()
    }

    /// Writes the store's session cookies (and sets the marker, so a later check can tell the
    /// process ended). Waits for a check under way, and saves nothing before the first one ran:
    /// the store would have none of the saved cookies yet.
    public func save() async {
        await save(checkingFirst: true)
    }

    private func save(checkingFirst: Bool) async {
        await ready?.value
        guard hasChecked else { return }
        let epoch = await vault.epoch
        let all = await cookies.allCookies()
        // The marker went with the session cookies (the process ended while Plain was active):
        // what the store has now is not the whole session. Put the saved ones back first.
        if !all.contains(where: { $0.name == Self.markerName && $0.domain == Self.markerURL.host() }) {
            guard checkingFirst else { return }
            await check().value
            return await save(checkingFirst: false)
        }
        let saved = all.filter { $0.domain != Self.markerURL.host() }.compactMap(SavedCookie.init)
        await vault.write(saved, epoch: epoch)
    }

    /// Clear History and Data or the profile's deletion: the saved cookies go, and a save on its
    /// way is dropped. The store's own data is removed by the caller.
    public func forget() async {
        await vault.remove()
    }

    nonisolated static func makeMarker() -> HTTPCookie? {
        HTTPCookie(properties: [
            .name: markerName, .value: "1", .domain: markerURL.host()!, .path: "/", .secure: "TRUE", .discard: "TRUE",
        ])
    }
}
#endif
