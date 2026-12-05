#if os(iOS)
import BrowserCore
import CallKit
import DesignSystem
import Observation
import os
import PerfSignposts
import Soundtrack
import UIKit
import UIKit.UIGestureRecognizerSubclass

/// One of Plain's own places (docs/research/lobby-music.md §1.2): a screen of the app, not of a
/// website, where the lobby music may play.
public enum LobbyPlace: String, Sendable, CaseIterable {
    case settings, history, favorites, readingList, archivedTabs, downloads, importBrowser
    /// Passport outside sign-up (sign-up has the intro's score).
    case passport
    /// The Messages list. Conversations stay quiet (owner decision 2): leave before one opens.
    case messagesList
}

/// The lobby music's main-actor face: Plain's places report themselves here, and it runs one
/// music run per visit through `LobbyRules`, which decide everything. The music is the intro's
/// piece in a calmer arrangement, heard (`Soundtrack`) and felt (`HapticCompanion`) on the one
/// saved choice the intro's glyphs and Settings > Music change.
///
/// Nothing here exists until a place first reports: no object, no observer, no defaults read at
/// launch or while browsing.
///
/// A sheet reports through `.lobbyPlace(_:)` on its root view. A screen that is not a sheet (the
/// Messages list, Passport) calls `LobbyMusic.enter(_:in:)` once it is in front, and
/// `LobbyMusic.leave(_:)` the instant it starts to go or something else covers it, and shows
/// `LobbyGlyph()` in its header before Done.
@MainActor
@Observable
public final class LobbyMusic {
    /// The one instance, made when a place first reports.
    public static var shared: LobbyMusic {
        if let existing { return existing }
        let made = LobbyMusic()
        existing = made
        return made
    }

    /// The instance if a place ever reported in this launch.
    public private(set) static var existing: LobbyMusic?

    /// Whether any tab has page media (the shell hands over `PageMediaPresence`'s answer); nil
    /// until it does, which blocks.
    public static var pageMedia: (() -> Bool)?

    /// The page-media answer changed.
    public static func pageMediaChanged() {
        existing?.refresh()
    }

    /// A place that is not a sheet is in front (its open transition finished), in `window`'s
    /// scene (nil: the scene in front). The caller answers for "no page shows": call it only
    /// where the place covers the page or the page is dimmed behind it.
    public static func enter(_ place: LobbyPlace, in window: UIWindow? = nil) {
        shared.enter(place, key: AnyHashable(place), window: window ?? frontWindow, cancelledDismissal: false)
    }

    /// The place started to go, or a page or a conversation covers it.
    public static func leave(_ place: LobbyPlace) {
        existing?.leave(key: AnyHashable(place))
    }

    /// The place's glyph shows: a run exists and a tap can change what is heard or felt. Never
    /// hidden for a choice (Off shows Off); hidden for an outside cause (other audio, a failure).
    public private(set) var glyphShown = false

    /// A lobby run exists (heard, felt or held).
    public var hasRun: Bool { rules.hasRun }

    @ObservationIgnored private var rules = LobbyRules()
    @ObservationIgnored private var places: [AnyHashable: (place: LobbyPlace, window: UIWindow?)] = [:]
    @ObservationIgnored private var run: SoundtrackRun?
    /// The haptic companion's token for the run.
    @ObservationIgnored private var felt: Int?
    @ObservationIgnored private var hapticObserver: Haptic.ObserverToken?
    @ObservationIgnored private var observers: [any NSObjectProtocol] = []
    @ObservationIgnored private var callObserver: CXCallObserver?
    @ObservationIgnored private var callDelegate: CallWatch?
    @ObservationIgnored private var keyboardUp = false
    @ObservationIgnored private var touchWatches: [ObjectIdentifier: LobbyTouchWatch] = [:]
    /// The windows with a list still moving after the finger left, and each one's look-again loop.
    @ObservationIgnored private var scrollPolls: [ObjectIdentifier: Task<Void, Never>] = [:]
    @ObservationIgnored private var dwellInterval: OSSignpostIntervalState?
    @ObservationIgnored private let enabled: Bool
    /// Lobby music exists in this launch.
    var isEnabled: Bool { enabled }
    /// Follows the soundtrack's audibility and the companion's availability (the glyph, and an
    /// intro's ring-out ending).
    @ObservationIgnored private var tracking = false

    init(arguments: [String] = ProcessInfo.processInfo.arguments) {
        // In isolated test runs only with the flags that ask for the music's engines.
        enabled = FixedChoices.lobbyMusicEnabled
            && (Soundtrack.launchMode(arguments: arguments) != .off || HapticCompanion.launchMode(arguments: arguments) != .off)
    }

    // MARK: Places

    func enter(_ place: LobbyPlace, key: AnyHashable, window: UIWindow?, cancelledDismissal: Bool) {
        guard enabled else { return }
        observeApp()
        // From the first place, before any rule is read: an intro's ring-out ending while a
        // place waits must wake the rules.
        track()
        places[key] = (place, window)
        if let window { watchTouches(in: window) }
        if cancelledDismissal { handle(.dismissalCancelled) }
        refresh()
    }

    func leave(key: AnyHashable) {
        guard let entry = places.removeValue(forKey: key) else { return }
        // Told to go silent before the dismissing sheet moves a frame.
        let interval = Signposts.signposter.beginInterval(Signposts.lobbyLeave, "\(entry.place.rawValue, privacy: .public)")
        refresh()
        Signposts.signposter.endInterval(Signposts.lobbyLeave, interval)
        if let window = entry.window, !places.values.contains(where: { $0.window === window }) { unwatchTouches(in: window) }
    }

    /// An intro's music began or ended (the arbiter): the lobby ends for it, and may come back
    /// after it.
    func musicOwnerChanged() {
        refresh()
    }

    /// A link (or another command) arrived and cut everything that sounded: the run is gone.
    func musicWasCut() {
        guard rules.hasRun else { return }
        dropRun()
        handle(.runLost)
    }

    // MARK: The rules

    private static var now: Double { ProcessInfo.processInfo.systemUptime }

    private static var frontWindow: UIWindow? {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }?.keyWindow
    }

    /// Reads every input again and hands the rules one snapshot.
    private func refresh() {
        handle(.snapshot(snapshot()))
    }

    private func snapshot() -> LobbyRules.Snapshot {
        var snapshot = LobbyRules.Snapshot()
        snapshot.enabled = enabled
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let placeScenes = places.values.compactMap { $0.window?.windowScene }
        // In front also while Plain is not active (a lock, Control Center): the soundtrack fades
        // itself out and back for those, on the same clock.
        snapshot.placeInFront = placeScenes.contains { $0.activationState == .foregroundActive || $0.activationState == .foregroundInactive }
        // A page shows in any foreground window of Plain's that has no place over it. (That
        // window may show the start screen or the switcher instead: quiet either way.)
        snapshot.pageShows = !FixedChoices.lobbyOverDimmedPage || scenes.contains { scene in
            scene.session.role == .windowApplication
                && (scene.activationState == .foregroundActive || scene.activationState == .foregroundInactive)
                && !placeScenes.contains { $0 === scene }
        }
        snapshot.pageMedia = Self.pageMedia?()
        snapshot.call = callObserver.map { $0.calls.contains { !$0.hasEnded } }
        snapshot.keyboard = keyboardUp
        snapshot.intro = IntroMusic.holdsMusic
        let process = ProcessInfo.processInfo
        snapshot.lowPower = process.isLowPowerModeEnabled
        snapshot.hot = process.thermalState == .serious || process.thermalState == .critical
        snapshot.guidedAccess = UIAccessibility.isGuidedAccessEnabled
        return snapshot
    }

    private func handle(_ event: LobbyRules.Event) {
        for command in rules.handle(event, now: Self.now) { perform(command) }
        updateGlyph()
    }

    private func perform(_ command: LobbyRules.Command) {
        switch command {
        case let .prepare(visit):
            dwellInterval = Signposts.signposter.beginInterval(Signposts.lobbyDwell)
            Soundtrack.shared.prepare(owner: visit)
            HapticCompanion.shared.prepare()
            track()
        case let .release(visit):
            endDwell("cancelled")
            Soundtrack.shared.releasePrepared(owner: visit)
        case .begin:
            endDwell("began")
            IntroMusic.lobbyBegan()
            // The companion first, so it is listening when the music's clock starts.
            felt = HapticCompanion.shared.begin(profile: .lobby)
            run = Soundtrack.shared.begin(.lobby)
            hapticObserver = Haptic.observe { _ in HapticCompanion.shared.uiHapticPlayed() }
        case let .hold(fade):
            run?.hold(fade: fade)
            Signposts.signposter.emitEvent(Signposts.lobbyHold, "\(fade == FixedChoices.lobbyLeaveCut ? "page" : "keyboard", privacy: .public)")
        case let .rejoin(fade):
            run?.rejoin(fade: fade)
            Signposts.signposter.emitEvent(Signposts.lobbyRejoin)
        case let .end(fade):
            switch fade {
            case .cut:
                // Silent in 60 ms, then gone. The feel is muted first, on the companion's own
                // ordered stream, so its fade-out is never felt over what took the music's place.
                run?.hold(fade: FixedChoices.lobbyLeaveCut)
                run?.end(.cut)
                if let felt {
                    HapticCompanion.shared.setTouching(true, run: felt)
                    HapticCompanion.shared.end(.cut, run: felt)
                }
            case .rest:
                run?.end(.fade)
                if let felt { HapticCompanion.shared.end(.fade, run: felt) }
            }
            dropRun()
        case let .feelHeld(held):
            if let felt { HapticCompanion.shared.setTouching(held, run: felt) }
            if held { Signposts.signposter.emitEvent(Signposts.lobbyHold, "touch") }
        case let .wake(wake, after):
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(after))
                guard let self else { return }
                // Every wake decides on what holds now, never on what held when it was set.
                self.refresh()
                self.handle(.wake(wake))
            }
        case let .gate(gate):
            Signposts.signposter.emitEvent(Signposts.lobbyGate, "\(gate.rawValue, privacy: .public)")
        }
    }

    private func endDwell(_ outcome: String) {
        guard let dwellInterval else { return }
        self.dwellInterval = nil
        Signposts.signposter.endInterval(Signposts.lobbyDwell, dwellInterval, "\(outcome, privacy: .public)")
    }

    private func dropRun() {
        run = nil
        felt = nil
        if let hapticObserver { Haptic.removeObserver(hapticObserver) }
        hapticObserver = nil
    }

    // MARK: The glyph

    /// With the music: shown once a run exists, unless an outside cause leaves it nothing to
    /// change. It never appears under a finger (it waits for the touch up).
    private func updateGlyph() {
        let wanted = rules.hasRun && (Soundtrack.shared.canChooseMusic || HapticCompanion.shared.isAvailable)
        guard wanted != glyphShown else { return }
        if wanted, rules.fingerDown { return }
        glyphShown = wanted
    }

    private func track() {
        guard !tracking else { return }
        tracking = true
        withObservationTracking {
            _ = Soundtrack.shared.audibility
            _ = HapticCompanion.shared.isAvailable
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.tracking = false
                self.track()
                // An intro's ring-out ending frees the music; the glyph follows what can be chosen.
                self.refresh()
            }
        }
    }

    // MARK: What the app is doing

    private func observeApp() {
        guard observers.isEmpty else { return }
        func observe(_ name: Notification.Name, _ change: @escaping @MainActor (LobbyMusic) -> Void = { _ in }) {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    change(self)
                    self.refresh()
                }
            })
        }
        observe(UIResponder.keyboardWillShowNotification) { $0.keyboardUp = true }
        observe(UIResponder.keyboardWillHideNotification) { $0.keyboardUp = false }
        observe(.NSProcessInfoPowerStateDidChange)
        observe(ProcessInfo.thermalStateDidChangeNotification)
        observe(UIAccessibility.guidedAccessStatusDidChangeNotification)
        observe(UIScene.didActivateNotification)
        observe(UIScene.willDeactivateNotification)
        observe(UIScene.didEnterBackgroundNotification)
        observe(UIScene.didDisconnectNotification)
        // Made at the first place, never at launch; its calls are read before any rule can hold.
        let observer = CXCallObserver()
        let delegate = CallWatch { [weak self] in self?.refresh() }
        observer.setDelegate(delegate, queue: .main)
        callObserver = observer
        callDelegate = delegate
    }

    // MARK: Touches (the haptic music waits for hands off and lists still)

    private func watchTouches(in window: UIWindow) {
        let id = ObjectIdentifier(window)
        guard touchWatches[id] == nil else { return }
        let watch = LobbyTouchWatch { [weak self, weak window] down in
            guard let self else { return }
            self.touchesChanged()
            if !down, let window { self.watchScrolling(in: window) }
        }
        window.addGestureRecognizer(watch)
        touchWatches[id] = watch
    }

    private func unwatchTouches(in window: UIWindow) {
        let id = ObjectIdentifier(window)
        guard let watch = touchWatches.removeValue(forKey: id) else { return }
        window.removeGestureRecognizer(watch)
        touchesChanged()
        if let poll = scrollPolls.removeValue(forKey: id) {
            poll.cancel()
            if scrollPolls.isEmpty { handle(.listMoving(false)) }
        }
    }

    /// A finger is down while any window of Plain's has one.
    private func touchesChanged() {
        let down = touchWatches.values.contains { $0.isDown }
        if down != rules.fingerDown { handle(.touch(down)) }
    }

    /// The finger left: a list it flicked may still move. One walk of the window's scroll views
    /// now and every `lobbyScrollPoll` until all are still; nothing per frame. Each window has
    /// its own loop, and the lists count as still only when every window's are.
    private func watchScrolling(in window: UIWindow) {
        let id = ObjectIdentifier(window)
        guard scrollPolls[id] == nil, Self.hasMovingList(in: window) else { return }
        if scrollPolls.isEmpty { handle(.listMoving(true)) }
        scrollPolls[id] = Task { [weak self, weak window] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(FixedChoices.lobbyScrollPoll))
                guard !Task.isCancelled, let self else { return }
                if let window, Self.hasMovingList(in: window) { continue }
                self.scrollPolls[id] = nil
                if self.scrollPolls.isEmpty { self.handle(.listMoving(false)) }
                return
            }
        }
    }

    private static func hasMovingList(in view: UIView) -> Bool {
        if let scroll = view as? UIScrollView, scroll.isDragging || scroll.isDecelerating { return true }
        return view.subviews.contains { !$0.isHidden && hasMovingList(in: $0) }
    }
}

/// CallKit's delegate: a call began, changed or ended.
private final class CallWatch: NSObject, CXCallObserverDelegate {
    private let changed: @MainActor () -> Void

    init(changed: @escaping @MainActor () -> Void) {
        self.changed = changed
    }

    nonisolated func callObserver(_ callObserver: CXCallObserver, callChanged call: CXCall) {
        Task { @MainActor in changed() }
    }
}

/// Sees every touch in a window and takes none: it never recognizes, never cancels and never
/// delays, so every control and gesture under it works as before.
final class LobbyTouchWatch: UIGestureRecognizer, UIGestureRecognizerDelegate {
    private let changed: (Bool) -> Void
    private var touches: Set<UITouch> = []

    var isDown: Bool { !touches.isEmpty }

    init(changed: @escaping (Bool) -> Void) {
        self.changed = changed
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
        delegate = self
    }

    private func update(_ change: () -> Void) {
        let was = isDown
        change()
        if isDown != was { changed(isDown) }
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        update { self.touches.formUnion(touches) }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        update { self.touches.subtract(touches) }
        if self.touches.isEmpty { state = .failed }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        update { self.touches.subtract(touches) }
        if self.touches.isEmpty { state = .failed }
    }

    override func reset() {
        update { touches = [] }
    }

    func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
    override func canPrevent(_ other: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by other: UIGestureRecognizer) -> Bool { false }
}
#endif
