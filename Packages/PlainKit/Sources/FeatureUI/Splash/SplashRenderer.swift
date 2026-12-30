#if canImport(UIKit)
import DesignSystem
import Metal
import QuartzCore
import Synchronization
import UIKit
import simd

/// Frame timing for the launch log, per drawn frame.
nonisolated struct SplashStats: Sendable {
    var targets: [CFTimeInterval] = []
    /// How long before its target each frame's callback ran.
    var leads: [CFTimeInterval] = []
    var encode: [CFTimeInterval] = []
    var gpu: [CFTimeInterval] = []
    var late = 0
    /// First frame drawn and scheduled (off the main thread), and the swap transaction (main thread).
    var firstFrame: CFTimeInterval = 0
    var swap: CFTimeInterval = 0

    var summary: String {
        func ms(_ v: Double) -> String { String(format: "%.2f", v * 1000) }
        func pct(_ a: [Double], _ q: Double) -> Double {
            guard !a.isEmpty else { return 0 }
            let s = a.sorted()
            return s[min(s.count - 1, Int((Double(s.count - 1) * q).rounded()))]
        }
        let gaps = zip(targets.dropFirst(), targets).map { $0 - $1 }
        let hist = Dictionary(grouping: gaps) { String(format: "%.1f", $0 * 1000) }
            .sorted { $0.key < $1.key }.map { "\($0.key)ms x\($0.value.count)" }.joined(separator: ", ")
        return "frames \(targets.count); interval p50 \(ms(pct(gaps, 0.5))) p95 \(ms(pct(gaps, 0.95))) "
            + "max \(ms(gaps.max() ?? 0)) ms [\(hist)]; GPU done after due \(late); "
            + "lead p50 \(ms(pct(leads, 0.5))) min \(ms(leads.min() ?? 0)) ms; "
            + "CPU encode p50 \(ms(pct(encode, 0.5))) max \(ms(encode.max() ?? 0)) ms; "
            + "GPU p50 \(ms(pct(gpu, 0.5))) max \(ms(gpu.max() ?? 0)) ms; first frame \(ms(firstFrame)) ms off main, swap \(ms(swap)) ms on main"
    }
}

/// The renderer's layer: made, set up and let go on the main thread, whoever holds it.
///
/// Off the main thread, setting a layer's own properties opens a Core Animation transaction,
/// and freeing a layer may. When the transaction commits, it can lay out the app's windows on
/// that thread. What the renderer does with `metal` off the main thread opens none: `device`,
/// `nextDrawable()`, a display link.
nonisolated final class SplashLayer: @unchecked Sendable {
    /// Unmanaged, so that the last reference is let go on the main thread (`deinit`).
    private nonisolated(unsafe) let held: Unmanaged<CAMetalLayer>
    var metal: CAMetalLayer { held.takeUnretainedValue() }

    /// All but its `device`, which the renderer's builder has (`SplashRenderer.make`).
    @MainActor init(layout: SplashLayout) {
        let layer = CAMetalLayer()
        layer.pixelFormat = .bgra8Unorm          // blend in gamma space, as Core Animation does
        layer.colorspace = SplashColor.space
        layer.isOpaque = false
        layer.framebufferOnly = true
        layer.contentsScale = layout.scale
        layer.frame = CGRect(origin: .zero, size: layout.size)
        layer.drawableSize = CGSize(width: (layout.size.width * layout.scale).rounded(), height: (layout.size.height * layout.scale).rounded())
        layer.maximumDrawableCount = 3
        held = .passRetained(layer)
    }

    deinit {
        nonisolated(unsafe) let held = held
        DispatchQueue.main.async { held.release() }
    }
}

/// Draws the dive into a `CAMetalLayer` from its own thread, clocked by a
/// `CAMetalDisplayLink`, so main-thread work while the app starts underneath can't stall it.
/// `make` draws the still first frame off the main thread; the main thread presents it once
/// the layer lies over the Core Animation splash (`presentFirstFrame`); `start()` then hands
/// over to the render thread.
///
/// The layer never presents with a transaction: a frame presented so could be lost when the
/// layer changed to presenting on its own.
///
/// `@unchecked Sendable`: one thread at a time owns the Metal state: the builder in `make`,
/// the main thread until `start()`, the render thread after it. Nothing here may open a Core
/// Animation transaction off the main thread (`SplashLayer`).
nonisolated final class SplashRenderer: NSObject, CAMetalDisplayLinkDelegate, @unchecked Sendable {
    private let surface: SplashLayer
    var layer: CAMetalLayer { surface.metal }
    private var painter: SplashPainter?
    /// The dive's start on `CACurrentMediaTime()`'s clock, the base of the Core Animation `beginTime`s.
    let t0: CFTimeInterval
    /// False on a first run: it draws the fold and rests on the landed mark.
    let dives: Bool
    private let slow: Double
    /// The corner folds first (`SplashFold`), ending `SplashFold.settle` before the dive's start.
    let folds: Bool
    private var drew = false
    private var landed = false
    private let onLanded: (@Sendable () -> Void)?
    private var link: CAMetalDisplayLink?
    private var running = true
    private var encodeTimes: [CFTimeInterval] = []
    private var targets: [CFTimeInterval] = []
    private var leads: [CFTimeInterval] = []
    private var firstDrawable: CAMetalDrawable?
    private let cancelled = Atomic(false)
    /// Held while a frame is handed to the GPU and while `cancel` marks the renderer stopped
    /// (true): once `cancel` has returned, no frame is committed.
    private let stopped = Mutex(false)
    private let loop = Mutex<CFRunLoop?>(nil)
    private let stats = Mutex(SplashStats())
    private let onFinish: @Sendable (SplashStats) -> Void

    private init(surface: SplashLayer, painter: SplashPainter, t0: CFTimeInterval, slow: Double, dives: Bool, onLanded: (@Sendable () -> Void)?, onFinish: @escaping @Sendable (SplashStats) -> Void) {
        self.surface = surface
        self.painter = painter
        folds = painter.folds
        self.dives = dives
        self.onLanded = onLanded
        self.t0 = t0
        self.slow = slow
        self.onFinish = onFinish
        super.init()
        layer.device = painter.kit.device
        encodeTimes.reserveCapacity(160)
        targets.reserveCapacity(160)
        leads.reserveCapacity(160)
    }

    /// Builds a renderer whose still first frame is drawn, ready to swap in. Off the main thread:
    /// the first GPU submission waits several milliseconds.
    ///
    /// `surface` is made on the main thread, for this renderer alone. `wanted`: whether the
    /// splash still wants a renderer; the frame goes to the GPU under it, so nothing is drawn for
    /// a splash that is gone or an app in the background. `folds`: its first frame is the corner
    /// lying flat, and it draws the fold before the dive (`onLanded` once it has landed, from the
    /// render thread). `grained`: the still splash it takes over from shows the grain.
    static func make(surface: SplashLayer, kit: SplashKit, layout: SplashLayout, t0: CFTimeInterval, slow: Double, wanted: SplashFlag,
                     folds: Bool = false, dives: Bool = true, grained: Bool = true, onLanded: (@Sendable () -> Void)? = nil,
                     onFinish: @escaping @Sendable (SplashStats) -> Void) throws -> SplashRenderer {
        guard wanted.isSet else { throw SplashError(description: "not wanted any more") }
        guard !folds || kit.fold != nil else { throw SplashError(description: "no fold kit") }
        // The pictures must be at the screen's scale, or the swap would show.
        guard abs(kit.art.scale - layout.scale) < 0.01 else { throw SplashError(description: "pictures are not at the screen's scale") }
        let painter = try SplashPainter(kit: kit, layout: layout, folds: folds, grained: grained)
        let r = SplashRenderer(surface: surface, painter: painter, t0: t0, slow: slow, dives: dives, onLanded: onLanded, onFinish: onFinish)
        let begin = CACurrentMediaTime()
        guard let drawable = r.layer.nextDrawable(), let cb = r.painter?.encode(t: -1, into: drawable.texture) else {
            throw SplashError(description: "no first frame")
        }
        guard wanted.whileSet({ cb.commit() }) else { throw SplashError(description: "not wanted any more") }
        // Finished, not only on its way: a renderer that can be chosen has its picture ready. A GPU
        // too slow for that leaves the splash to Core Animation.
        cb.waitUntilCompleted()
        guard cb.status == .completed else { throw SplashError(description: "no first frame") }
        r.firstDrawable = drawable
        let spent = CACurrentMediaTime() - begin
        r.stats.withLock { $0.firstFrame = spent }
        return r
    }

    @MainActor
    func presentFirstFrame() {
        firstDrawable?.present()
        firstDrawable = nil
    }

    func noteSwap(_ seconds: CFTimeInterval) {
        stats.withLock { $0.swap = seconds }
    }

    /// The render thread draws every later frame and then frees everything. Call after
    /// `presentFirstFrame`.
    @MainActor
    func start() {
        let thread = Thread { [self] in self.renderLoop() }
        thread.name = "PlainSplash"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    /// Stops early. Any thread. The render thread is woken to stop, whether or not the display
    /// link ever calls again. A renderer that never started is simply freed.
    func cancel() {
        cancelled.store(true, ordering: .relaxed)
        stopped.withLock { $0 = true }
        loop.withLock { loop in
            guard let loop else { return }
            CFRunLoopPerformBlock(loop, CFRunLoopMode.defaultMode.rawValue) { [self] in self.finish() }
            CFRunLoopWakeUp(loop)
        }
    }

    #if DEBUG
    /// Tests only: the render thread wakes this much late.
    var lag: CFTimeInterval = 0
    #endif

    /// Lets a renderer go that never started: it has no thread that would free its Metal state.
    @MainActor
    func discard() {
        cancel()
        firstDrawable = nil
        painter = nil
    }

    private func renderLoop() {
        #if DEBUG
        if lag > 0 { Thread.sleep(forTimeInterval: lag) }
        #endif
        let link = CAMetalDisplayLink(metalLayer: layer)
        link.preferredFrameRateRange = SpringDriver.fullFrameRateRange
        link.delegate = self
        link.add(to: .current, forMode: .default)
        self.link = link
        loop.withLock { $0 = CFRunLoopGetCurrent() }
        if cancelled.load(ordering: .relaxed) { running = false }
        while running {
            _ = RunLoop.current.run(mode: .default, before: .distantFuture)
        }
        loop.withLock { $0 = nil }
        link.invalidate()
        self.link = nil
        painter = nil
        let encode = encodeTimes, targets = self.targets, leads = self.leads
        // Let the last command buffers report their GPU time first.
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) { [self] in
            var s = self.stats.withLock { $0 }
            s.encode = encode
            s.targets = targets
            s.leads = leads
            self.onFinish(s)
        }
    }

    func metalDisplayLink(_ link: CAMetalDisplayLink, needsUpdate update: CAMetalDisplayLink.Update) {
        guard running, !cancelled.load(ordering: .relaxed) else { return finish() }
        var t = (update.targetPresentationTimestamp - t0) / slow
        // The first run: the landed mark stays as it is until the intro has it.
        if !dives { t = min(t, -0.001) }
        let done = t >= SplashTimeline.duration
        // The first frame once more at once, so that the layer has two pictures before the still
        // splash goes.
        let still = !drew && t < 0 && t + (folds ? SplashFold.added : 0) < 0
        if t < 0 && !done && !still {
            guard folds, !landed, t + SplashFold.added >= 0 else { return }
        }
        let begin = CACurrentMediaTime()
        if !still { leads.append(update.targetPresentationTimestamp - begin) }
        // The last frame is empty: the opening has cleared the screen by then.
        guard let cb = painter?.encode(t: done ? .infinity : t, into: update.drawable.texture) else { return finish() }
        if folds, !landed, t < 0, t + SplashFold.added >= SplashFold.duration {
            landed = true
            onLanded?()
        }
        let due = update.targetPresentationTimestamp
        // The still frame, and the wait after it, are none of the motion's frames.
        if !still { cb.addCompletedHandler { [self] cb in
            let gpu = cb.gpuEndTime - cb.gpuStartTime
            let late = cb.gpuEndTime > due
            self.stats.withLock {
                $0.gpu.append(gpu)
                if late { $0.late += 1 }
            }
        } }
        let committed = stopped.withLock { stopped -> Bool in
            guard !stopped else { return false }
            cb.present(update.drawable)
            cb.commit()
            return true
        }
        guard committed else { return finish() }
        drew = true
        guard !still else { return }
        encodeTimes.append(CACurrentMediaTime() - begin)
        targets.append(due)
        if done { finish() }
    }

    private func finish() {
        running = false
        CFRunLoopStop(CFRunLoopGetCurrent())
    }
}
#endif
