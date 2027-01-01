#if canImport(UIKit)
import BrowserCore
import os
import PerfSignposts
import Storage
import UIKit
import WebKit

/// Keeps a website data store's cookies across the end of WebKit's network process, which holds
/// session cookies (most sign-ins use them) in memory only and writes the others to disk only now
/// and then. Without this the user comes back signed out after iOS ends Plain, or that process
/// alone, in the background (docs/decisions.md, "Logins survive the app being ended").
///
/// - **Save:** in the background, the store's cookies go to its `SessionCookieVault` (file
///   protection, no backup).
/// - **Marker:** a session cookie of Plain's own on a reserved name, never sent anywhere, goes with
///   the others when the process ends.
/// - **Restore:** at launch and on every return, when the marker is missing, the saved cookies the
///   store lacks (and that have not expired) are put back before any page of the store loads
///   (`ready`). A cookie the store has is never replaced.
///
/// Private tabs' stores never get a keeper: nothing of theirs is ever written.
@MainActor
public final class SessionCookieKeeper {
    /// `.invalid` is reserved (RFC 2606): no request ever goes there.
    nonisolated static let markerURL = URL(string: "https://session.plain.invalid/")!
    nonisolated static let markerName = "plain-session"

    private let cookies: WKHTTPCookieStore
    private let vault: SessionCookieVault
    private let isProtectedDataAvailable: () -> Bool
    private var observers: [any NSObjectProtocol] = []
    /// The check and restore under way; nil once settled. The pool's loads wait for it.
    public private(set) var ready: Task<Void, Never>?
    /// Set once a check found the marker, or put the saved cookies back and set it: a save before
    /// that would write over the saved cookies with fewer (the device stayed locked since launch).
    private var hasChecked = false
    /// The last check found the marker gone: WebKit's network process ended, and pages'
    /// sessionStorage with it (the pool puts a reloaded page's saved one back).
    public private(set) var lastCheckFoundLoss = false
    /// Restores run, and cookies put back (tests and the log).
    public private(set) var restores = 0
    public private(set) var restoredCookies = 0
    /// Above zero while a clear runs: nothing is saved or put back. For ever once the store's
    /// profile is deleted.
    private var forgetting = 0
    /// False once loads stopped waiting for the check under way (`sessionCookiesWait`): a late
    /// restore could replace what a page set since, so it puts nothing back.
    private var restoreAllowed = true
    /// A save follows each change of the store's cookies (`saveDelay`), so a sign-out (a cookie
    /// deleted) reaches the file before WebKit's process can end.
    private var changes: ChangeObserver?
    private let saveDelay: Duration
    private var pendingSave: Task<Void, Never>?

    static let logger = Logger(subsystem: Signposts.subsystem, category: "sessionCookies")

    /// `observesApp`: save on entering the background and check on returning; tests drive `save()`
    /// and `check()` themselves.
    public init(
        store: WKWebsiteDataStore, vault: SessionCookieVault, observesApp: Bool = true,
        saveDelay: Duration = EngineChoices.cookieSaveDelay,
        isProtectedDataAvailable: @escaping () -> Bool = { UIApplication.shared.isProtectedDataAvailable }
    ) {
        cookies = store.httpCookieStore
        self.vault = vault
        self.saveDelay = saveDelay
        self.isProtectedDataAvailable = isProtectedDataAvailable
        let changes = ChangeObserver()
        self.changes = changes
        cookies.add(changes)
        changes.onChange = { [weak self] in self?.scheduleSave() }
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
        if let changes { cookies.remove(changes) }
        pendingSave?.cancel()
    }

    /// One at a time.
    private func scheduleSave() {
        guard forgetting == 0, pendingSave == nil else { return }
        pendingSave = Task { [weak self, saveDelay] in
            try? await Task.sleep(for: saveDelay)
            guard let self else { return }
            self.pendingSave = nil
            await self.save()
        }
    }

    /// Whether the pool must wait before loading a page in this store.
    public var isHolding: Bool { ready != nil }

    /// Starts a check (and a restore when the marker is gone), unless one is under way. Returns
    /// once it has settled.
    @discardableResult
    public func check() -> Task<Void, Never> {
        if let ready { return ready }
        if running == nil { restoreAllowed = true }
        let work = running ?? Task { [weak self] in
            await self?.checkNow()
            self?.running = nil
        }
        running = work
        // Never longer than `sessionCookiesWait`: a network process slow to start must not leave
        // the page blank. The check goes on after that.
        let gate = Task { [weak self] in
            await withWebKitTimeout(fallback: (), timeout: EngineChoices.sessionCookiesWait) { done in
                Task { await work.value; done(()) }
            }
            // Loads go ahead now: a restore still on its way must not write over them.
            if let self, self.running == work { self.restoreAllowed = false }
            self?.ready = nil
        }
        ready = gate
        return gate
    }

    /// The check itself, which the gate (`ready`) may stop waiting for.
    private var running: Task<Void, Never>?

    private func checkNow() async {
        let signposter = Signposts.signposter
        let interval = signposter.beginInterval(Signposts.sessionCookiesCheck)
        defer { signposter.endInterval(Signposts.sessionCookiesCheck, interval) }
        // Locked (a launch in the background): the file can't be read yet. Loads go ahead without
        // the saved cookies; `protectedDataDidBecomeAvailable` checks again.
        guard isProtectedDataAvailable(), forgetting == 0 else { return }
        // Every cookie, never `cookies(for: markerURL)`: a request that carries a URL can crash a
        // launch. On iOS 27 WebKit's message holds only a reference to the URL while WebKit first
        // reads the app's app-bound domains, then reads it after it was freed (docs/decisions.md,
        // "The launch cookie check asks for every cookie").
        // No answer: the network process is frozen. Nothing is put back, and the next return checks
        // again.
        guard let hasMarker = await webKit({ [cookies] in
            await cookies.allCookies().contains { SavedCookie(keyOf: $0).isMarker }
        }) else { return }
        lastCheckFoundLoss = !hasMarker
        guard !hasMarker else {
            hasChecked = true
            return
        }
        guard case .cookies(let saved) = await vault.read(), await restore(saved) else { return }
        guard let marker = Self.makeMarker(), await webKit({ [cookies] in await cookies.setCookie(marker) }) != nil else { return }
        hasChecked = true
    }

    /// False when it could not (no answer from WebKit, loads no longer waiting, a clear under way):
    /// the marker stays unset, so the next return checks again and no save writes over the file
    /// meanwhile.
    private func restore(_ saved: [SavedCookie]) async -> Bool {
        guard !saved.isEmpty else { return true }
        let start = ContinuousClock.now
        // Asked again, not taken from the check: a page already open may have set a cookie while
        // the file was read.
        guard let present = await webKit({ [cookies] in Set(await cookies.allCookies().map { SavedCookie(keyOf: $0).key }) }) else {
            return false
        }
        guard restoreAllowed, forgetting == 0 else { return false }
        let now = Date()
        let missing = saved.filter { !present.contains($0.key) && !$0.hasExpired(at: now) }.compactMap(\.cookie)
        // All at once: each is a message to the network process, answered in order.
        let done = await webKit { [cookies] in
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let left = Countdown(missing.count) { continuation.resume() }
                for cookie in missing {
                    cookies.setCookie(cookie) { MainActor.assumeIsolated { left.tick() } }
                }
            }
        }
        guard done != nil else { return false }
        restores += 1
        restoredCookies += missing.count
        let took = ContinuousClock.now - start
        let ms = Double(took.components.seconds) * 1000 + Double(took.components.attoseconds) / 1e15
        Self.logger.notice("restored \(missing.count) cookies of \(saved.count) in \(ms, format: .fixed(precision: 1)) ms")
        return true
    }

    /// Nil when WebKit's network process has not answered within `EngineChoices.sessionCookiesWait`
    /// (a frozen one may never answer).
    private func webKit<Value: Sendable>(_ call: @escaping @MainActor () async -> Value) async -> Value? {
        await withWebKitTimeout(fallback: nil, timeout: EngineChoices.sessionCookiesWait) { done in
            Task { done(await call()) }
        }
    }

    /// Inside a background task, so the write ends before iOS suspends the app.
    private func saveInBackground() async {
        let background = BackgroundWork.begin("Plain.saveSessionCookies")
        defer { background?.end() }
        await save()
    }

    /// Also sets the marker. Waits for a check under way, and saves nothing before one has run: the
    /// store would not have the saved cookies yet, and the file would lose them.
    public func save() async {
        await save(checkingFirst: true)
    }

    private func save(checkingFirst: Bool) async {
        await running?.value
        guard hasChecked, forgetting == 0 else { return }
        let epoch = await vault.epoch
        guard let all = await webKit({ [cookies] in await cookies.allCookies().compactMap { SavedCookie($0) } }) else {
            return
        }
        // The marker went with the session cookies (the process ended while Plain was active): what
        // the store has now is not the whole session. Put the saved ones back first.
        if !all.contains(where: \.isMarker) {
            guard checkingFirst else { return }
            await check().value
            return await save(checkingFirst: false)
        }
        guard forgetting == 0 else { return }
        await vault.write(all.filter { !$0.isMarker }, epoch: epoch)
    }

    /// The saved cookies go while `clear` removes the store's own data. Nothing is saved or put
    /// back from the start until `clear` has ended (for ever with `permanently`, the profile
    /// deleted): a check under way finishes first, a save already on its way is dropped
    /// (`SessionCookieVault.epoch`), and the file is removed again after `clear`.
    public func forget(permanently: Bool = false, while clear: () async -> Void = {}) async {
        forgetting += 1
        pendingSave?.cancel()
        pendingSave = nil
        await running?.value
        await vault.remove()
        await clear()
        await vault.remove()
        if !permanently { forgetting -= 1 }
    }

    nonisolated static var markerDomain: String { markerURL.host()! }

    nonisolated static func makeMarker() -> HTTPCookie? {
        HTTPCookie(properties: [
            .name: markerName, .value: "1", .domain: markerDomain, .path: "/", .secure: "TRUE", .discard: "TRUE",
        ])
    }
}
/// WebKit wants an `NSObject`.
private final class ChangeObserver: NSObject, WKHTTPCookieStoreObserver {
    var onChange: (@MainActor () -> Void)?

    nonisolated func cookiesDidChange(in cookieStore: WKHTTPCookieStore) {
        MainActor.assumeIsolated { onChange?() }
    }
}

/// Calls `done` once `tick()` has been called `count` times (at once for none).
@MainActor
private final class Countdown {
    private var left: Int
    private let done: () -> Void

    init(_ count: Int, done: @escaping () -> Void) {
        left = count
        self.done = done
        if count == 0 { done() }
    }

    func tick() {
        left -= 1
        if left == 0 { done() }
    }
}

extension SavedCookie {
    /// Only what identifies a cookie (`key`), for the presence check.
    init(keyOf cookie: HTTPCookie) {
        self.init(name: cookie.name, value: "", domain: cookie.domain, path: cookie.path, isSecure: false, isHTTPOnly: false, sameSite: nil)
    }

    var isMarker: Bool { name == SessionCookieKeeper.markerName && domain == SessionCookieKeeper.markerDomain }
}
#endif
