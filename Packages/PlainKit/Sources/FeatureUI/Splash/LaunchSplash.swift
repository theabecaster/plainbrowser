import BrowserCore
import Foundation
import Synchronization

/// Whether a launch opens with the splash (docs/state-rules.md, "Launch splash").
public nonisolated enum SplashGate {
    /// An isolated test run (`TestIsolation`, any build) shows no splash unless this argument is
    /// given: hundreds of UI tests launch the app, and none of them is about the splash. The perf
    /// launch tests and the splash's own tests pass it, in Release too, so the launch they measure
    /// is the one a user gets.
    public static let argument = "-PlainSplash"

    /// - Parameters:
    ///   - alreadyPlayed: this process showed (or decided about) a splash before: only the first
    ///     scene of a cold launch plays it, never a second window or a return from the background.
    ///   - launchedForCommand: a link from another app, a widget, a shortcut
    ///     or Handoff started the app: the page comes first.
    ///   - isNewWindow: the scene was asked for by "Open in New Window".
    public static func shouldPlay(arguments: [String], alreadyPlayed: Bool, launchedForCommand: Bool, isNewWindow: Bool) -> Bool {
        guard FixedChoices.launchSplashEnabled, !alreadyPlayed, !launchedForCommand, !isNewWindow else { return false }
        if TestIsolation.mode(for: arguments) != .off { return arguments.contains(argument) }
        return true
    }
}

/// What a splash plays, decided as the scene connects (docs/decisions.md, "Launch splash: the
/// fold on every splash"). When a splash shows at all is `SplashGate`'s; this is what it does.
nonisolated struct SplashPlan: Sendable, Equatable {
    /// The P's corner lies flat on the first frame and turns over before the dive.
    var folds: Bool
    /// The first frame is the mark pressed into the icon's paper, and it bursts out before the fold.
    var presses: Bool
    /// The most the first frame waits for the splash's and the fold's pictures: the first-run
    /// launch only, behind the system's launch screen. Every other launch never waits; pictures
    /// not drawn in time mean no splash (or no fold) that launch.
    var firstFrameWait: Double
    /// The fold's and the dive's taps are asked for. `HapticCuePlayer` applies the rest of the
    /// rules (the music glyph, Low Power Mode, a hot phone); they play over other audio and in a call.
    var haptics: Bool

    /// - Parameters:
    ///   - firstRun: the intro is under the splash.
    ///   - reduceMotion: no fold and no taps: the folded mark, then a crossfade (on a first run, of the paper alone).
    ///   - spares: Low Power Mode or a hot phone: no imprint, as on the start screen.
    init(firstRun: Bool, reduceMotion: Bool, spares: Bool = false) {
        folds = FixedChoices.splashFolds && !reduceMotion
        presses = folds && !spares
        firstFrameWait = firstRun && folds ? FixedChoices.splashFirstRunWait : 0
        haptics = FixedChoices.splashHaptics && !reduceMotion
    }

    /// How long the still splash shows after the first frame before anything moves, given the
    /// seconds since the process started. The dive waits out the system's fade from its launch
    /// screen (`splashHandoff`) and starts no sooner than `splashMinimumTime`. With the fold first,
    /// the mark is on screen through the turn, so the minimum counts the turn, and the corner, a
    /// small motion, starts once the fade is over (`splashFoldHandoff`): the dive comes about
    /// 0.3 s later than without the fold, not 0.46 s (design review, 2026-12-07).
    ///
    /// `rises`: the imprint stands first (`splashRiseHandoff`), then the mark comes up out of it
    /// (`SplashRise`).
    static func stillHold(elapsed: Double, folds: Bool, rises: Bool = false) -> Double {
        if rises { return FixedChoices.splashRiseHandoff }
        return folds
            ? max(FixedChoices.splashMinimumTime - SplashFold.added - elapsed, FixedChoices.splashFoldHandoff)
            : max(FixedChoices.splashMinimumTime - elapsed, FixedChoices.splashHandoff)
    }

    /// When each piece starts, in seconds from the first frame's callback. The rise is a piece in front:
    /// from the moment the mark lies flat everything is as it is without it, the still mark first
    /// (`splashFoldHandoff`), then the fold, the beat and the dive.
    static func starts(elapsed: Double, folds: Bool, rises: Bool, slow k: Double = 1) -> (rise: Double?, fold: Double?, dive: Double) {
        var at = stillHold(elapsed: elapsed, folds: folds, rises: rises)
        var rise: Double?, fold: Double?
        if rises {
            rise = at
            at += SplashRise.duration * k + FixedChoices.splashFoldHandoff
        }
        if folds {
            fold = at
            at += SplashFold.added * k
        }
        return (rise, fold, at)
    }
}

/// Debug-build launch arguments for the splash (docs/development.md): `-PlainSplashIcon
/// Night|Coral|Paper|Dawn` shows that icon's world without changing the Home Screen icon,
/// `-PlainSplashSlow 6` plays the dive six times slower, `-PlainSplashHold 2` waits 2 s longer
/// first, `-PlainSplashPath iris` forces the Core Animation iris and `-PlainSplashPath dive` leaves
/// the fold to Core Animation and the dive to the renderer. `-PlainSplashStall 400` blocks the main
/// thread for 400 ms where the renderer takes over, `-PlainSplashStallAt before|busy|after|renderer`: before the
/// swap, right after it with other layer changes of the same turn still open, or right after it; `renderer`
/// lets the main thread run and holds the renderer's own thread instead.
nonisolated struct SplashDebug: Sendable, Equatable {
    var icon: AppIconChoice?
    var slow = 1.0
    var hold = 0.0
    var irisOnly = false
    /// The renderer draws the dive alone.
    var diveOnly = false
    enum StallPlace: String { case before, busy, after, renderer }
    var stall = 0.0
    var stallAt = StallPlace.busy

    init(arguments: [String]) {
        #if DEBUG
        func value(after flag: String) -> String? {
            arguments.firstIndex(of: flag).flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil }
        }
        icon = value(after: "-PlainSplashIcon").flatMap { name in AppIconChoice.allCases.first { $0.rawValue.lowercased() == name.lowercased() } }
        slow = max(value(after: "-PlainSplashSlow").flatMap(Double.init) ?? 1, 1)
        hold = max(value(after: "-PlainSplashHold").flatMap(Double.init) ?? 0, 0)
        irisOnly = value(after: "-PlainSplashPath") == "iris"
        diveOnly = value(after: "-PlainSplashPath") == "dive"
        stall = max(value(after: "-PlainSplashStall").flatMap(Double.init) ?? 0, 0) / 1000
        stallAt = value(after: "-PlainSplashStallAt").flatMap(StallPlace.init) ?? .busy
        #endif
    }

    /// Tests only: the main thread is held here, as by other work of the start.
    @MainActor func stalls(at places: StallPlace...) {
        #if DEBUG
        if stall > 0, places.contains(stallAt) { Thread.sleep(forTimeInterval: stall) }
        #endif
    }
}

/// A value another thread is making: taken if it is there (the main thread never waits for one),
/// waited for (a background queue) or handed to a callback once it is there.
///
/// `@unchecked Sendable`: every access to the state is under the lock.
nonisolated final class SplashFuture<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private let ready = DispatchSemaphore(value: 0)
    private var done = false
    private var value: Value?
    private var waiters: [@Sendable (Value?) -> Void] = []

    /// Nil: it could not be made.
    func fulfill(_ made: Value?) {
        let waiting = lock.withLock { () -> [@Sendable (Value?) -> Void] in
            guard !done else { return [] }
            done = true
            value = made
            defer { waiters = [] }
            return waiters
        }
        ready.signal()
        for waiter in waiting { waiter(made) }
    }

    var isDone: Bool { lock.withLock { done } }

    /// The value if it is made by now; nil when it is not, or could not be made. Never waits.
    func take() -> Value? {
        lock.withLock { value }
    }

    /// Waits at most `seconds` for it: the first-run launch only, while the system's launch
    /// screen still shows, so nothing on screen waits (`FixedChoices.splashFirstRunWait`).
    func wait(upTo seconds: Double) -> Value? {
        guard ready.wait(timeout: .now() + seconds) == .success else { return nil }
        ready.signal()
        return lock.withLock { value }
    }

    /// Blocks until it is made. Never on the main thread.
    func wait() -> Value? {
        ready.wait()
        ready.signal()
        return lock.withLock { value }
    }

    /// Calls `handler` once, now if the value is made, else when it is (on the making thread).
    func whenReady(_ handler: @escaping @Sendable (Value?) -> Void) {
        let now = lock.withLock { () -> Value?? in
            if done { return .some(value) }
            waiters.append(handler)
            return nil
        }
        if let now { handler(now) }
    }
}

/// A flag one thread clears and others act on. Starts set. `whileSet` runs its body only while
/// the flag is set and holds off `clear` until the body is done, so once `clear` has returned
/// nothing guarded by the flag is running or will run.
nonisolated final class SplashFlag: Sendable {
    private let flag = Mutex(true)

    var isSet: Bool { flag.withLock { $0 } }

    func clear() { flag.withLock { $0 = false } }

    /// False when the flag was already cleared, and the body did not run.
    @discardableResult
    func whileSet(_ body: () -> Void) -> Bool {
        flag.withLock { set in
            if set { body() }
            return set
        }
    }
}

#if canImport(UIKit)
import Darwin
import DesignSystem
import PerfSignposts
import Soundtrack
import UIKit
import os

/// The launch splash and the dive through the P (docs/decisions.md, "Launch splash: through the
/// P"): the chosen icon's world over the app from the first frame, then the camera goes into the
/// P's counter, and the opening grows until the
/// app fills the screen.
///
/// The app never waits for it. The browser (or the intro) is built, laid out and interactive
/// underneath from its own first frame; the splash is a window above that passes every touch
/// through. Its pictures are drawn and its shaders compiled off the main thread from the moment
/// the scene connects (`init`); the first frame takes the pictures only if they are drawn (it never waits), and the
/// dive takes the GPU renderer only if it is ready a little before the start, else Core
/// Animation plays a plain iris. A touch, a link from another app, typing, or the app leaving
/// the foreground ends it at once.
///
/// One per process: only the first scene of a cold launch makes one (`SplashGate`).
public final class LaunchSplash {
    /// How a splash ended, for the signpost and the tests.
    public enum Ending: String, Sendable {
        /// The GPU dive ran to its end.
        case metal
        /// The Core Animation iris ran to its end.
        case iris
        /// Reduce Motion: a fade.
        case crossfade
        /// A touch, typing, a link or a resize ended it early.
        case skipped
        /// The first run: the mark went on as the intro's own.
        case handed
        /// The app left the foreground.
        case left
        /// Its pictures were not drawn in time for the first frame: no splash this launch.
        case missed
    }

    /// In an isolated test run the window under the splash carries an accessibility element with
    /// this identifier once the splash has ended; its value says how (`Ending`) and, after a GPU
    /// dive, the frame timing.
    public static let reportIdentifier = "plainLaunchSplash"

    nonisolated static let log = Logger(subsystem: Signposts.subsystem, category: "launch")
    /// A splash was made, or decided against, in this process.
    private static var decided = false

    /// Above the browser's window and the intro's.
    private static let windowLevel = UIWindow.Level.alert + 1

    private weak var scene: UIWindowScene?
    private let debug: SplashDebug
    private let art = SplashFuture<SplashArt>()
    private let kit = SplashFuture<SplashKit>()
    private let iris = SplashFuture<SplashIrisArt>()
    /// The fold's pictures (`SplashFold`).
    private let foldArt = SplashFuture<SplashFoldArt>()
    /// The mark's relief (`SplashImprint`).
    private let imprint = SplashFuture<SplashImprintArt>()
    /// The field's grain (`SplashGrain`). `SplashArt` never waits for it.
    private let grain = SplashFuture<SplashBitmap>()
    /// The size the paper's pictures are made for: the scene's as it connects.
    private let paperSize: CGSize
    /// Plain's paper has its grain here (`Paper`).
    private let textured: Bool
    /// What this splash plays: the fold and the taps (not under Reduce Motion), and how long its
    /// first frame may wait for the pictures (the first-run launch only).
    private let plan: SplashPlan
    /// When the fold starts, once scheduled.
    private var foldStart: CFTimeInterval?
    /// Between scheduling the fold and choosing who draws it.
    private var foldChoosing = false
    /// Core Animation plays the fold (the renderer was not ready for it): when it lands. The
    /// renderer can still draw the dive, from then on.
    private var caFoldEnd: CFTimeInterval?
    /// Whether a renderer is still wanted for the fold. Read by the renderer's builder.
    private let foldInRenderer = SplashFlag()
    private var foldInterval: OSSignpostIntervalState?
    /// The fold's and the dive's haptics (`SplashHaptics`); nil when they must not play.
    private var haptics: HapticCuePlayer?
    private var window: SplashWindow?
    private var view: LaunchSplashView?
    private var content: () -> UIView? = { nil }
    private var renderer: SplashRenderer?
    /// The dive's start, once scheduled.
    private var t0: CFTimeInterval?
    /// Between scheduling the dive and choosing who draws it.
    private var choosing = false
    private var firstFrameDone = false
    private var clock: [(step: String, uptime: Double)] = []
    private var sceneActive = false
    private var ended = false
    private var typing: NSObjectProtocol?
    /// Whether a GPU renderer is still wanted: until the splash ends or Core Animation is chosen.
    /// Read by the renderer's builder on its own queue.
    private let wantsRenderer = SplashFlag()
    private var firstFrame: FirstFrame?
    private var splashInterval: OSSignpostIntervalState?
    private var diveInterval: OSSignpostIntervalState?
    /// Called once, when the splash is gone (or was never shown), with how it ended: an update
    /// intro shows only after one that ran to its end (docs/research/update-intro.md §3.4).
    public var onEnd: ((Ending) -> Void)?
    /// Called once, when the app starts to show: `FixedChoices.splashKeyboardAt` into the dive,
    /// or when the splash ends sooner. The keyboard of a search-first launch waits for this.
    public var onOpening: (() -> Void)?

    /// The intro under a first run's splash: with no dive, it takes the mark as the fold has landed.
    private weak var intro: IntroViewController?
    private var handsOver: Bool { intro != nil && plan.folds }

    /// The first run (docs/decisions.md, "First run: one logo"): `intro` waits for the splash, then the
    /// mark on the screen is its own.
    public func leads(into intro: IntroViewController) {
        self.intro = intro
        intro.waitsForLaunchSplash = true
        onOpening = { [weak intro] in intro?.launchSplashIsOpening() }
    }

    /// The still moment after the fold: the intro shows the same picture under the splash, and the
    /// splash goes two frames later, when that is on the screen.
    private func handOver() {
        guard !ended, let view, let layout = view.layout else { return }
        guard let intro, intro.takeMark(SplashHandover(art: view.art, layout: layout, haptics: haptics)) else { return end() }
        let wait = max((t0 ?? 0) - CACurrentMediaTime(), Self.handoverLead)
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in self?.finish(.handed) }
    }

    /// Two frames at 60 Hz.
    private static let handoverLead = 2.0 / 60

    /// The app's status bar text under the splash: light over a dark app.
    private func appStatusBarIsLight() -> Bool? {
        guard let window = content()?.window, var shown = window.rootViewController else { return nil }
        while let child = shown.childForStatusBarStyle { shown = child }
        switch shown.preferredStatusBarStyle {
        case .lightContent: return true
        case .darkContent: return false
        default: return window.traitCollection.userInterfaceStyle == .dark
        }
    }

    /// The splash's status bar becomes the app's (`SplashViewController.handStatusBar`).
    private func handStatusBar(duration: TimeInterval) {
        guard let controller = window?.rootViewController as? SplashViewController, let light = appStatusBarIsLight() else { return }
        controller.handStatusBar(light: light, duration: duration)
    }

    private func opening() {
        let open = onOpening
        onOpening = nil
        open?()
    }

    /// Decides whether this launch has a splash and, if so, starts drawing its pictures and
    /// compiling its shaders off the main thread. Call it as early as the scene connects, before
    /// the browser is built: that work then runs while the main thread builds the first frame.
    /// - Parameter firstRun: the intro is under the splash: its first frame may wait a little for
    ///   the pictures (`FixedChoices.splashFirstRunWait`). Every splash folds (`SplashPlan`).
    public init?(scene: UIWindowScene, arguments: [String], launchedForCommand: Bool, isNewWindow: Bool, firstRun: Bool = false) {
        let play = SplashGate.shouldPlay(
            arguments: arguments, alreadyPlayed: Self.decided, launchedForCommand: launchedForCommand, isNewWindow: isNewWindow
        )
        Self.decided = true
        guard play else { return nil }
        let signposter = Signposts.signposter
        let build = signposter.beginInterval(Signposts.launchSplashBuild, "prepare")
        defer { signposter.endInterval(Signposts.launchSplashBuild, build) }
        self.scene = scene
        debug = SplashDebug(arguments: arguments)
        // The icon's world, as the Home Screen shows it (the same light and dark).
        let theme = SplashTheme.theme(for: debug.icon ?? AppIcons.current)
        let scale = scene.traitCollection.displayScale
        let process = ProcessInfo.processInfo
        plan = SplashPlan(
            firstRun: firstRun, reduceMotion: Motion.prefersCrossfade,
            spares: process.isLowPowerModeEnabled || process.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue
        )
        let art = art, kit = kit, foldArt = foldArt, imprint = imprint, grain = grain
        textured = scene.traitCollection.accessibilityContrast != .high && !UIAccessibility.isReduceTransparencyEnabled
        let layout = SplashLayout(size: scene.effectiveGeometry.coordinateSpace.bounds.size, scale: scale)
        paperSize = layout.size
        let sized = layout.size.width > 0 && layout.size.height > 0
        let cacheEnabled = SplashDiskCache.isEnabled(arguments: arguments)
        // First-run launches may synchronously wait up to `splashFirstRunWait` for these pictures,
        // and their cache is cold anyway: skip disk reads so no filesystem latency enters the
        // first-frame critical path, while still persisting in the background for warm launches.
        let readBitmapCache = cacheEnabled && !firstRun
        // A start that left pictures out (Low Power Mode, less motion, more contrast) kept only some.
        if cacheEnabled, plan.folds, plan.presses, textured, sized { Self.keptFor = (debug.icon ?? AppIcons.current, layout) }
        DispatchQueue.global(qos: .userInitiated).async {
            let dir = cacheEnabled ? SplashDiskCache.directory() : nil
            art.fulfill(SplashArt.draw(theme: theme, scale: scale, cacheDirectory: dir, readCache: readBitmapCache))
        }
        if textured, sized {
            DispatchQueue.global(qos: .userInitiated).async {
                let dir = cacheEnabled ? SplashDiskCache.directory() : nil
                grain.fulfill(SplashGrain.tile(theme: theme, layout: layout, in: dir, reads: readBitmapCache))
            }
        } else {
            grain.fulfill(nil)
        }
        // Beside the splash's own pictures, on another thread, so they never delay those.
        if plan.folds {
            DispatchQueue.global(qos: .userInitiated).async {
                let dir = cacheEnabled ? SplashDiskCache.directory() : nil
                foldArt.fulfill(SplashFoldArt.draw(theme: theme, scale: scale, cacheDirectory: dir, readCache: readBitmapCache))
            }
        }
        if plan.presses, sized {
            DispatchQueue.global(qos: .userInitiated).async {
                let dir = cacheEnabled ? SplashDiskCache.directory() : nil
                imprint.fulfill(SplashImprintArt.draw(theme: theme, layout: layout, in: dir, reads: readBitmapCache))
            }
        } else {
            imprint.fulfill(nil)
        }
        // Reduce Motion fades; it needs no renderer.
        guard !Motion.prefersCrossfade, !debug.irisOnly else {
            kit.fulfill(nil)
            return
        }
        let kicked = CACurrentMediaTime()
        let folds = plan.folds, foldWanted = foldInRenderer
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let dir = cacheEnabled ? SplashDiskCache.directory() : nil
                let built = try SplashKit(
                    art: {
                        var pictures = art.wait()
                        pictures?.grain = grain.wait()
                        return pictures
                    }, fold: folds ? { foldArt.wait() } : nil, wantsFold: { foldWanted.isSet },
                    cacheDirectory: dir
                )
                Self.log.debug("""
                    splash kit: library \(built.libraryTime * 1000, format: .fixed(precision: 1)) ms, \
                    pipelines \(built.pipelineTime * 1000, format: .fixed(precision: 1)) ms \
                    (archive \(built.archiveHit ? "hit" : "miss", privacy: .public), \
                    total \(built.compileTime * 1000, format: .fixed(precision: 1)) ms), \
                    whole kit \(built.buildTime * 1000, format: .fixed(precision: 1)) ms, \
                    ready \((CACurrentMediaTime() - kicked) * 1000, format: .fixed(precision: 1)) ms after the scene connected
                    """)
                kit.fulfill(built)
            } catch {
                Self.log.error("splash kit failed: \(String(describing: error), privacy: .public)")
                kit.fulfill(nil)
            }
        }
    }

    /// The icon changed: its splash's pictures are drawn and kept now, off the main thread, so the
    /// next start only reads them.
    static func prepare(for icon: AppIconChoice, layout: SplashLayout?) {
        guard let layout, SplashDiskCache.isEnabled(arguments: ProcessInfo.processInfo.arguments) else { return }
        let theme = SplashTheme.theme(for: icon)
        // Asked for as the app leaves the screen: iOS lets it finish before it stops the process.
        ProcessInfo.processInfo.performExpiringActivity(withReason: "Splash pictures") { expired in
            guard !expired else { return }
            DispatchQueue.global(qos: .utility).sync {
                guard let dir = SplashDiskCache.directory() else { return }
                _ = SplashArt.draw(theme: theme, scale: layout.scale, cacheDirectory: dir, writeSynchronously: true)
                _ = SplashFoldArt.draw(theme: theme, scale: layout.scale, cacheDirectory: dir, writeSynchronously: true)
                _ = SplashGrain.tile(theme: theme, layout: layout, in: dir, writeSynchronously: true)
                _ = SplashImprintArt.draw(theme: theme, layout: layout, in: dir, writeSynchronously: true)
                Task { @MainActor in keptFor = (icon, layout) }
            }
        }
    }

    /// What the kept pictures were last made or read for: the icon and the window's size.
    private static var keptFor: (icon: AppIconChoice, layout: SplashLayout)?

    /// The app leaves the screen. If its window has another size than the splash was drawn for (folded,
    /// turned, resized), or there was no splash, the next start's pictures are made now, not then.
    public static func prepareNextStart(in scene: UIWindowScene) {
        let layout = SplashLayout(size: scene.effectiveGeometry.coordinateSpace.bounds.size, scale: scene.traitCollection.displayScale)
        guard layout.size.width > 0, layout.size.height > 0, keptFor?.icon != AppIcons.current || keptFor?.layout != layout else { return }
        prepare(for: AppIcons.current, layout: layout)
    }

    // MARK: First frame

    /// Puts the splash over the app, before the first frame is committed. `content` is the view
    /// the app shows under it (the browser's, or the intro's), asked for when the dive starts.
    public func show(over content: @escaping () -> UIView?) {
        guard !ended, window == nil, let scene else { return }
        let signposter = Signposts.signposter
        let build = signposter.beginInterval(Signposts.launchSplashBuild, "show")
        let began = CACurrentMediaTime()
        defer {
            signposter.endInterval(Signposts.launchSplashBuild, build)
            mainCost.append(("show", CACurrentMediaTime() - began))
        }
        // Only if the pictures are drawn by now (they are started as the scene connects and take a
        // few milliseconds; the browser's build since then takes many times that). The first
        // frame never waits for them: a launch that outran them goes on with no splash.
        self.content = content
        note("shown")
        // The first-run launch: the intro under it is up in a moment, often before the pictures
        // are drawn (owner's Duo, 2026-12-05: no fold and no haptics on a fresh install). That
        // launch only, the first frame waits a little for them, behind the system's launch screen.
        // Every other launch builds the browser meanwhile, which takes longer: it never waits.
        let wait = plan.firstFrameWait
        let deadline = CACurrentMediaTime() + wait
        guard var art = wait > 0 ? art.wait(upTo: wait) : art.take() else {
            Self.log.error("splash pictures not ready for the first frame: no splash")
            Signposts.signposter.emitEvent(Signposts.launchSplash, "missed")
            return finish(.missed)
        }
        // The fold's pictures too, if they are drawn by now; else this launch has no fold (the
        // first frame never waits for them either).
        var fold: SplashFoldArt?
        if plan.folds {
            fold = wait > 0 ? foldArt.wait(upTo: max(0, deadline - CACurrentMediaTime())) : foldArt.take()
            if fold == nil {
                foldNote = "fold missed"
                // The kit, still being built, skips the fold's part: the dive never waits for it.
                foldInRenderer.clear()
                Self.log.error("fold pictures not ready for the first frame: no fold")
                Signposts.signposter.emitEvent(Signposts.launchSplashFold, "missed")
            }
        }
        let paperFrom = CACurrentMediaTime()
        art.grain = wait > 0 ? grain.wait(upTo: max(0, deadline - CACurrentMediaTime())) : grain.take()
        if art.grain == nil {
            // The field stays flat to the end, and the kit, still being built, does not wait for the tile.
            grain.fulfill(nil)
            if textured { Self.log.error("grain not ready for the first frame: a flat field") }
        }
        // And the imprint, by the same rule, and only on paper as grained as it is: without it the splash
        // opens with the mark as it is. The first run waits no longer for it, all pictures share the one
        // wait. Its light is colored for the place of the mark on one size of screen.
        var pressed: SplashImprintArt?
        if plan.presses, fold != nil {
            let fits = scene.effectiveGeometry.coordinateSpace.bounds.size == paperSize && !(textured && art.grain == nil)
            pressed = !fits ? nil : wait > 0 ? imprint.wait(upTo: max(0, deadline - CACurrentMediaTime())) : imprint.take()
            if pressed == nil {
                riseNote = "imprint missed"
                Self.log.error("imprint not ready for the first frame: the splash opens with the mark")
            }
        }
        if wait > 0 { mainCost.append(("wait for the paper", CACurrentMediaTime() - paperFrom)) }
        let controller = SplashViewController(art: art, fold: fold, imprint: pressed)
        let window = SplashWindow(windowScene: scene)
        window.windowLevel = Self.windowLevel
        window.backgroundColor = .clear
        window.rootViewController = controller
        window.onTouch = { [weak self] in self?.end() }
        window.isHidden = false
        controller.splash.onResize = { [weak self] in self?.end() }
        self.window = window
        // Background work that holds the main thread waits for the splash (`MainThreadQuiet`).
        MainThreadQuiet.hold()
        view = controller.splash
        splashInterval = signposter.beginInterval(Signposts.launchSplash)
        // Typing on a hardware keyboard goes to the search field under the splash: show it.
        typing = NotificationCenter.default.addObserver(forName: UITextField.textDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.end() }
        }
        sceneActive = scene.activationState == .foregroundActive
        // The clock starts from what is on screen: a display link's first callback comes at the
        // vsync after the first frame went to the render server (a dispatch to the main queue can
        // run before that commit).
        firstFrame = FirstFrame { [weak self] in
            self?.firstFrame = nil
            self?.firstFrameDone = true
            self?.note("first frame")
            self?.scheduleIfReady()
        }
    }

    /// Calls back once, at the first display-link callback after it is made.
    private final class FirstFrame: NSObject {
        private let done: () -> Void
        private var link: CADisplayLink?

        init(_ done: @escaping () -> Void) {
            self.done = done
            super.init()
            let link = CADisplayLink(target: self, selector: #selector(fire(_:)))
            link.add(to: .main, forMode: .common)
            self.link = link
        }

        @objc private func fire(_ link: CADisplayLink) {
            link.invalidate()
            self.link = nil
            done()
        }

        func cancel() {
            link?.invalidate()
            link = nil
        }
    }

    /// When the splash's steps came, in ms since the process started: read by isolated test runs.
    private func note(_ step: String) {
        guard TestIsolation.isActive, let uptime = Self.processUptime() else { return }
        clock.append((step, uptime))
    }

    /// The scene is on screen and active (the app delegate's scene callback).
    public func sceneDidBecomeActive() {
        if !sceneActive { note("active") }
        sceneActive = true
        scheduleIfReady()
    }

    // MARK: The dive

    /// Schedules the dive once the first frame is out and the scene is active: no sooner than
    /// `splashMinimumTime` after the process started, nor `splashHandoff` after this moment.
    private func scheduleIfReady() {
        guard !ended, t0 == nil, firstFrameDone, sceneActive, let view else { return }
        view.layoutIfNeeded()
        // The layout found another size, and ended the splash.
        guard !ended else { return }
        guard let layout = view.layout else { return finish(.missed) }
        let elapsed = Self.processUptime() ?? 0
        let rises = view.hasImprint
        let starts = SplashPlan.starts(elapsed: elapsed, folds: view.hasFold, rises: rises, slow: debug.slow)
        note(String(format: "starts in %.0f, dive in %.0f from", ((starts.rise ?? starts.fold ?? starts.dive) + debug.hold) * 1000, (starts.dive + debug.hold) * 1000))
        // The taps' engine starts now, off the main thread, well before the first tap. The fold's
        // pictures missed: the dive is still felt.
        if plan.haptics {
            let signposter = Signposts.signposter
            let made = signposter.beginInterval(Signposts.launchSplashBuild, "haptics")
            let began = CACurrentMediaTime()
            haptics = HapticCuePlayer.make()
            mainCost.append(("haptics", CACurrentMediaTime() - began))
            signposter.endInterval(Signposts.launchSplashBuild, made)
        }
        let now = CACurrentMediaTime() + debug.hold
        // The mark strains at the paper and bursts through it first; each piece is felt on its own clock.
        if let rise = starts.rise {
            let began = CACurrentMediaTime()
            view.playRise(at: now + rise, slow: debug.slow)
            mainCost.append(("rise", CACurrentMediaTime() - began))
            haptics?.play(SplashHaptics.press(slow: debug.slow), atHost: now + rise, last: false)
            haptics?.play(SplashHaptics.burst(slow: debug.slow), atHost: now + rise, last: false)
            riseNote = "imprint"
        }
        // The corner folds first, once the system's fade is over, and the dive starts once it
        // has landed and settled. Whoever draws the dive draws the fold, so the choice is made
        // before the fold starts.
        let folds = view.hasFold
        if let fold = starts.fold {
            foldStart = now + fold
            // Felt on the fold's own clock, whoever draws it.
            haptics?.play(SplashHaptics.fold(slow: debug.slow), atHost: now + fold, last: false)
        }
        let start = now + starts.dive
        t0 = start

        if Motion.prefersCrossfade {
            // A first run: the intro takes the mark, still, and fades the paper under it.
            if intro != nil {
                DispatchQueue.main.asyncAfter(deadline: .now() + max(start - Self.handoverLead - CACurrentMediaTime(), 0)) { [weak self] in self?.handOver() }
                return
            }
            view.crossfade(t0: start, duration: Motion.crossfadeDuration) { [weak self] in self?.finish(.crossfade) }
            // The status bar fades to the app's with the picture, not after it (Codex review).
            DispatchQueue.main.asyncAfter(deadline: .now() + max(start - CACurrentMediaTime(), 0)) { [weak self] in
                self?.opening()
                self?.handStatusBar(duration: Motion.crossfadeDuration)
            }
            return
        }

        // A first run: no dive. The renderer, if it is ready, draws the fold alone.
        if handsOver {
            choosing = folds
            foldChoosing = folds
            if folds { buildRenderer(layout: layout, start: start) } else { foldInRenderer.clear() }
            DispatchQueue.main.asyncAfter(deadline: .now() + max(start - Self.handoverLead - CACurrentMediaTime(), 0)) { [weak self] in self?.handOver() }
            chooseFoldInTime()
            return
        }

        // The iris's own pictures, in case Core Animation plays the dive.
        let theme = view.art.theme, iris = iris
        DispatchQueue.global(qos: .userInitiated).async {
            iris.fulfill(SplashIrisArt.draw(theme: theme, layout: layout))
        }
        // Put in while the splash is still (the hole is hidden under the ring), never mid-dive.
        iris.whenReady { [weak self] made in
            Task { @MainActor in
                guard let self, let made, !self.ended, self.choosing else { return }
                self.view?.setIrisArt(made)
            }
        }

        choosing = true
        foldChoosing = folds
        if !folds { foldInRenderer.clear() }
        // For the dive alone it is made once Core Animation has the fold (`chooseFold`).
        if !folds || !debug.diveOnly { buildRenderer(layout: layout, start: start) }
        // The fold's deadline; the dive's, after it.
        chooseFoldInTime()
        let wait = max(start - FixedChoices.splashRendererLead - CACurrentMediaTime(), 0)
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
            guard let self else { return }
            self.choose(nil, why: self.kit.isDone && self.kit.take() == nil ? "no renderer" : "renderer not ready in time")
        }
    }

    /// The fold's deadline: whoever is ready draws it (`chooseFold`).
    private func chooseFoldInTime() {
        guard let foldStart else { return }
        let wait = max(foldStart - FixedChoices.splashRendererLead - CACurrentMediaTime(), 0)
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
            guard let self else { return }
            self.chooseFold(nil, why: self.kit.isDone && self.kit.take() == nil ? "no renderer" : "renderer not ready in time")
        }
    }

    /// Once the kit is built, draws the renderer's first frame off the main thread, then chooses:
    /// a renderer that draws the fold goes to `chooseFold`, one for the dive alone to `choose`.
    private func buildRenderer(layout: SplashLayout, start: CFTimeInterval) {
        let slow = debug.slow, grained = view?.hasGrain == true, dives = !handsOver
        let finished: @Sendable (SplashStats) -> Void = { [weak self] stats in
            Task { @MainActor in self?.rendererFinished(stats) }
        }
        let wanted = wantsRenderer, foldWanted = foldInRenderer
        // Made here, on the main thread: a layer set up off it can lay out the app there (`SplashLayer`).
        let began = CACurrentMediaTime()
        let surface = SplashLayer(layout: layout)
        mainCost.append(("layer", CACurrentMediaTime() - began))
        let landed: @Sendable () -> Void = { [weak self] in
            Task { @MainActor in self?.foldLanded() }
        }
        kit.whenReady { [weak self] kit in
            // No renderer (Metal failed, or the iris was asked for): Core Animation plays the dive,
            // chosen at the deadline, by when its own pictures are drawn.
            guard let kit else { return }
            let note = String(format: "kit %.1f ms (shaders %.1f)", kit.buildTime * 1000, kit.compileTime * 1000)
            Task { @MainActor in self?.kitNote = note }
            DispatchQueue.global(qos: .userInteractive).async {
                let made: SplashRenderer?
                let why: String
                // Made for the fold (while that is still open) or for the dive alone.
                let forFold = foldWanted.isSet
                do {
                    // Its own pool: whatever still points at the layer goes while `surface` is held.
                    made = try autoreleasepool {
                        try SplashRenderer.make(surface: surface, kit: kit, layout: layout, t0: start, slow: slow, wanted: wanted,
                                                folds: forFold, dives: dives, grained: grained, onLanded: landed, onFinish: finished)
                    }
                    why = ""
                } catch {
                    made = nil
                    why = String(describing: error)
                }
                Task { @MainActor in
                    // A failed fold attempt goes to `chooseFold` too: Core Animation turns the corner
                    // and the dive can still have a renderer.
                    if forFold { self?.chooseFold(made, why: why) } else { self?.choose(made, why: why) }
                }
            }
        }
    }

    /// Chooses who draws the fold, once: the renderer if it arrived in time (it then draws the
    /// dive too), else Core Animation, and the renderer may still take the dive once the corner
    /// has landed (as for a splash without the fold, `splashRendererLead` before it).
    private func chooseFold(_ made: SplashRenderer?, why: String) {
        guard foldChoosing, !ended, let foldStart, let view, let layout = view.layout else {
            made?.cancel()   // already chosen; a late renderer is simply dropped
            return
        }
        foldChoosing = false
        let began = CACurrentMediaTime()
        defer { mainCost.append(("fold", CACurrentMediaTime() - began)) }
        foldInterval = Signposts.signposter.beginInterval(Signposts.launchSplashFold)
        if let made, made.folds, CACurrentMediaTime() < foldStart - FixedChoices.splashRendererLead / 2 {
            Self.log.debug("splash: the fold on the GPU")
            foldNote = "fold gpu"
            return choose(made, why: why)
        }
        made?.cancel()
        foldInRenderer.clear()
        Self.log.debug("splash: the fold in Core Animation (\(made == nil ? why : "renderer too close to the fold", privacy: .public))")
        foldNote = "fold ca"
        let k = debug.slow
        caFoldEnd = foldStart + SplashFold.duration * k
        // The fold in Core Animation (the fallback, as Pteron keeps one): the same turn about the
        // crease, as flat layers.
        view.playFold(at: foldStart, slow: k) { [weak self] in self?.foldLanded() }
        guard !handsOver else {
            choosing = false
            wantsRenderer.clear()
            return
        }
        // A renderer for the dive alone. A kit still being built makes it when it is done (the
        // pending builder reads the cleared flag); a built kit's fold attempt is spent, so one
        // more is made now.
        if let t0, kit.isDone || debug.diveOnly { buildRenderer(layout: layout, start: t0) }
    }

    /// The fold has landed (the renderer's report, or Core Animation's completion).
    private func foldLanded() {
        guard let foldInterval else { return }
        Signposts.signposter.endInterval(Signposts.launchSplashFold, foldInterval, "landed")
        self.foldInterval = nil
    }

    /// Chooses who draws the dive, once: the GPU renderer if it arrived in time, else Core Animation.
    private func choose(_ made: SplashRenderer?, why: String) {
        guard choosing, !ended, let t0, let view else {
            made?.cancel()   // already chosen; a late renderer is simply dropped
            return
        }
        // Core Animation is turning the corner: a renderer for the dive swaps in once it has landed.
        if let made, let caFoldEnd, CACurrentMediaTime() < caFoldEnd {
            DispatchQueue.main.asyncAfter(deadline: .now() + (caFoldEnd - CACurrentMediaTime())) { [weak self] in
                guard let self else { return made.cancel() }
                self.choose(made, why: why)
            }
            return
        }
        choosing = false
        if handsOver {
            // It draws the fold and rests on the landed mark.
            guard let made else { return }
            swap(to: made, in: view)
            return
        }
        let now = CACurrentMediaTime()
        // A main thread blocked past the start would skip the beginning: start a beat later instead.
        let start = max(t0, now + 0.03)
        let k = debug.slow
        diveInterval = Signposts.signposter.beginInterval(Signposts.launchSplashDive)
        // A renderer that draws the fold must be in before the fold starts.
        let chooseBy = made?.folds == true ? (foldStart ?? t0) : t0
        if let made, now < chooseBy - FixedChoices.splashRendererLead / 2 {
            guard swap(to: made, in: view) else { return }
            // Should the render thread never report back, the splash still goes.
            DispatchQueue.main.asyncAfter(deadline: Self.deadline(start + SplashTimeline.duration * k + 0.5)) { [weak self] in self?.finish(.metal) }
        } else {
            wantsRenderer.clear()
            made?.cancel()
            let reason = made == nil ? why : "renderer too close to the start"
            Self.log.debug("splash: Core Animation (\(reason, privacy: .public))")
            frames = reason
            if let iris = iris.take(), !view.hasIrisArt { view.setIrisArt(iris) }
            guard view.hasIrisArt else {
                // Without its own pictures the iris has no hole to open: fade instead.
                if let diveInterval { Signposts.signposter.endInterval(Signposts.launchSplashDive, diveInterval, "crossfade") }
                diveInterval = nil
                view.crossfade(t0: start, duration: Motion.crossfadeDuration) { [weak self] in self?.finish(.crossfade) }
                DispatchQueue.main.asyncAfter(deadline: Self.deadline(start)) { [weak self] in
                    self?.opening()
                    self?.handStatusBar(duration: Motion.crossfadeDuration)
                }
                return
            }
            view.playIris(t0: start, slow: k) { [weak self] in self?.finish(.iris) }
        }
        // The dive's build-up, from the dive's own start.
        haptics?.play(SplashHaptics.dive(slow: k), atHost: start)
        // The status bar turns to the app's as the opening clears the top of the screen.
        DispatchQueue.main.asyncAfter(deadline: Self.deadline(start + FixedChoices.splashStatusBarAt * k)) { [weak self] in
            self?.handStatusBar(duration: 0.15 * k)
        }
        DispatchQueue.main.asyncAfter(deadline: Self.deadline(start + FixedChoices.splashKeyboardAt * k)) { [weak self] in
            self?.opening()
        }
        // The app settles from a little large to its size as the opening grows.
        if let content = content() {
            let length = (SplashTimeline.duration - SplashTimeline.diveStart) * k
            let zoom = CASpringAnimation(perceptualDuration: length, bounce: 0)
            zoom.keyPath = "transform.scale"
            zoom.fromValue = FixedChoices.splashContentZoom
            zoom.toValue = 1.0
            zoom.beginTime = start + SplashTimeline.diveStart * k
            zoom.duration = zoom.settlingDuration
            zoom.fillMode = .backwards
            zoom.preferredFrameRateRange = LaunchSplashView.frameRate
            content.layer.add(zoom, forKey: Self.zoomKey)
        }
    }

    /// `time` on the layers' clock, read now: the swap before it may have taken a while.
    private static func deadline(_ time: CFTimeInterval) -> DispatchTime {
        .now() + max(time - CACurrentMediaTime(), 0)
    }

    /// False when the splash ended in it (`LaunchSplashView.show`).
    @discardableResult
    private func swap(to made: SplashRenderer, in view: LaunchSplashView) -> Bool {
        debug.stalls(at: .before)
        #if DEBUG
        // Some other layer changed in this turn: the swap's transaction is inside that one.
        if debug.stall > 0, debug.stallAt == .busy { content()?.layer.zPosition = 0.001 }
        if debug.stallAt == .renderer { made.lag = debug.stall }
        #endif
        guard view.show(made, while: { !ended }) else { return false }
        renderer = made
        debug.stalls(at: .busy, .after)
        return true
    }

    private static let zoomKey = "launchSplashZoom"

    private func rendererFinished(_ stats: SplashStats) {
        let summary = stats.summary + (kitNote.map { "; " + $0 } ?? "")
        Self.log.debug("splash: \(summary, privacy: .public)")
        Signposts.signposter.emitEvent(Signposts.launchSplashFrames, "\(summary, privacy: .public)")
        frames = summary
        // On a first run it only drew the fold: whatever ended it, the mark is handed on at its time.
        guard !handsOver else { return }
        finish(.metal)
    }

    /// After a GPU dive its frame timing; after an iris, why the GPU did not draw it.
    private var frames: String?
    /// The kit's build times, for the frame report.
    private var kitNote: String?
    /// Who drew the fold ("fold gpu", "fold ca") or that its pictures missed the first frame
    /// ("fold missed"), for the report; nil before the fold is chosen and under Reduce Motion.
    private var foldNote: String?
    /// "imprint" when the mark rose out of the paper, "imprint missed" when its pictures were late.
    private var riseNote: String?
    /// The main thread's time in the splash's own steps (its first frame, the haptic player, the
    /// fold's choice and Core Animation's fold), for the report.
    private var mainCost: [(String, CFTimeInterval)] = []
    private var mainNote: String? {
        mainCost.isEmpty ? nil : "main " + mainCost.map { "\($0.0) " + String(format: "%.2f", $0.1 * 1000) }.joined(separator: ", ") + " ms"
    }

    // MARK: Ending

    /// Ends the splash now: a touch, typing, a link from another app or a resize. A short fade,
    /// while the app underneath already has the touch.
    public func end() {
        guard !ended, let view else { return finish(.skipped) }
        handStatusBar(duration: FixedChoices.splashSkipFade)
        // Ended before the dive started: during the fold, or before that, with no fold at all.
        let now = CACurrentMediaTime()
        if let foldStart, let t0, now < t0 { foldNote = now < foldStart ? nil : (foldNote ?? "fold") + " cut short" }
        ended = true
        choosing = false
        wantsRenderer.clear()
        haptics?.stop()
        content()?.layer.removeAnimation(forKey: Self.zoomKey)
        // After this turn: `end` runs inside the touch's hit test, and the keyboard's return is
        // not something to start from in there.
        DispatchQueue.main.async { [weak self] in self?.opening() }
        if view.staysInCoreAnimation() {
            // The renderer waited for the landing: it has nothing to show any more.
            renderer?.cancel()
            renderer = nil
        }
        view.fadeOut(duration: FixedChoices.splashSkipFade) { [weak self] in self?.remove(.skipped) }
    }

    /// The app left the foreground: the splash goes at once, with nothing drawn in the background.
    public func sceneDidLeave() {
        content()?.layer.removeAnimation(forKey: Self.zoomKey)
        ended = true
        choosing = false
        remove(.left)
    }

    private func finish(_ ending: Ending) {
        guard !ended else { return }
        ended = true
        choosing = false
        remove(ending)
    }

    private func remove(_ ending: Ending) {
        guard window != nil || onEnd != nil || splashInterval != nil else { return }
        // A dive that ran to its end has played its last tap, and the intro has a first run's; one cut short stops at once.
        if ending != .metal && ending != .iris && ending != .handed { haptics?.stop() }
        haptics = nil
        if let foldInterval { Signposts.signposter.endInterval(Signposts.launchSplashFold, foldInterval, "\(ending.rawValue, privacy: .public)") }
        foldInterval = nil
        wantsRenderer.clear()
        firstFrame?.cancel()
        firstFrame = nil
        renderer?.cancel()
        renderer = nil
        if let typing { NotificationCenter.default.removeObserver(typing) }
        typing = nil
        let host = content()?.window
        // Whatever path ends it (iris, crossfade, the dive's end), the status bar is the app's
        // before the window goes.
        handStatusBar(duration: 0)
        if window != nil { MainThreadQuiet.release() }
        window?.isHidden = true
        window?.rootViewController = nil
        window = nil
        view = nil
        let signposter = Signposts.signposter
        if let diveInterval { signposter.endInterval(Signposts.launchSplashDive, diveInterval, "\(ending.rawValue, privacy: .public)") }
        if let splashInterval {
            let why = ending == .iris ? frames.map { " (\($0))" } ?? "" : ""
            signposter.endInterval(Signposts.launchSplash, splashInterval, "\(ending.rawValue, privacy: .public)\(why, privacy: .public)")
        }
        diveInterval = nil
        splashInterval = nil
        report(ending, in: host)
        opening()
        let done = onEnd
        onEnd = nil
        content = { nil }
        done?(ending)
    }

    /// An isolated test run reads how the splash ended from an invisible element in the app's window.
    private func report(_ ending: Ending, in host: UIWindow?) {
        guard TestIsolation.isActive, let host else { return }
        let marker = UIView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
        marker.isUserInteractionEnabled = false
        marker.isAccessibilityElement = true
        marker.accessibilityIdentifier = Self.reportIdentifier
        marker.accessibilityLabel = "Launch splash"
        marker.accessibilityValue = [ending.rawValue, riseNote, foldNote, "clock " + clock.map { String(format: "%@ %.0f", $0.step, $0.uptime * 1000) }.joined(separator: ", "), mainNote, SplashDiskCache.taken, frames].compactMap(\.self).joined(separator: "; ")
        host.addSubview(marker)
    }

    /// Seconds since this process started (the user's tap, roughly).
    nonisolated static func processUptime() -> CFTimeInterval? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0 else { return nil }
        let tv = info.kp_proc.p_un.__p_starttime
        let start = Double(tv.tv_sec) + Double(tv.tv_usec) / 1_000_000
        let elapsed = Date().timeIntervalSince1970 - start
        return elapsed >= 0 && elapsed < 60 ? elapsed : nil
    }
}
#endif
