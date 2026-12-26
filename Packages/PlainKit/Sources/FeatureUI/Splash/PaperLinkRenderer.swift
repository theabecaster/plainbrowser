#if canImport(UIKit)
import Metal
import QuartzCore
import Synchronization

/// A layer drawn from its own thread, at the time each frame will be seen, so the shell's work in the
/// tap's turn (bars, a sidebar, a layout) holds none of it back: the frame round the page
/// (`FrameFoldRenderer`) and the ink's surface (`InkFillRenderer`). A subclass says what a frame shows.
///
/// The link, the subclass's targets and the last frame belong to the render thread, which holds the
/// renderer until it has cleaned up after itself: nobody waits for it.
nonisolated class PaperLinkRenderer: NSObject, CAMetalDisplayLinkDelegate, @unchecked Sendable {
    /// What was drawn, for the signpost.
    struct Record: Sendable {
        var frames = 0
        /// Media time the first frame was for.
        var first = 0.0
        var last = 0.0
        /// The longest wait between two frames, and how many came more than half a frame late.
        var gap = 0.0
        var late = 0
        var encodeMost = 0.0
        var encodeSum = 0.0
        /// The slowest frame on the GPU, and all of them.
        var gpuMost = 0.0
        var gpuSum = 0.0
    }

    let layer = CAMetalLayer()
    let scale: Double
    private let queue: MTLCommandQueue
    private let name: String
    private let frameRates: CAFrameRateRange
    private let recorded = Mutex(Record())
    private let wanted = Atomic(true)
    private let started = Atomic(false)
    /// Held to stop, and to send a frame off: none is sent after `stop`.
    private let sending = Mutex(())
    private let loop = Mutex<CFRunLoop?>(nil)
    private var lastCommit: MTLCommandBuffer?

    init(device: MTLDevice, queue: MTLCommandQueue, scale: CGFloat, name: String, frameRates: CAFrameRateRange = .init(minimum: 80, maximum: 120, preferred: 120)) {
        self.queue = queue
        self.scale = Double(scale)
        self.name = name
        self.frameRates = frameRates
        super.init()
        layer.device = device
        layer.pixelFormat = .bgra8Unorm
        layer.colorspace = SplashColor.space
        layer.isOpaque = false
        layer.framebufferOnly = true
        // Three: with two, the frame's way back missed two single frames on the test iPhone (120 Hz),
        // always the ones where the paper first shows.
        layer.maximumDrawableCount = 3
        layer.contentsScale = scale
    }

    /// Draws one frame, on the render thread. False: nothing to show.
    func draw(into target: MTLTexture, at time: Double, with cb: MTLCommandBuffer) -> Bool { false }

    /// The last thing on the render thread: what `draw` made goes.
    func cleanUp() {}

    var record: Record { recorded.withLock { $0 } }
    func recordAgain() { recorded.withLock { $0 = Record() } }

    func start() {
        guard wanted.load(ordering: .relaxed), !started.exchange(true, ordering: .relaxed) else { return }
        let thread = Thread { [self] in run() }
        thread.name = name
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    /// No new frame starts from here on. Returns at once: a frame being worked out ends on its own thread,
    /// into a layer its caller has taken off the screen.
    func stop() {
        sending.withLock { _ in wanted.store(false, ordering: .relaxed) }
        loop.withLock { loop in
            guard let loop else { return }
            CFRunLoopPerformBlock(loop, CFRunLoopMode.defaultMode.rawValue) { CFRunLoopStop(loop) }
            CFRunLoopWakeUp(loop)
        }
    }

    private func run() {
        loop.withLock { $0 = CFRunLoopGetCurrent() }
        // Stopped before the thread began.
        guard wanted.load(ordering: .relaxed) else { return loop.withLock { $0 = nil } }
        let link = makeLink()
        while wanted.load(ordering: .relaxed) {
            _ = RunLoop.current.run(mode: .default, before: .distantFuture)
        }
        loop.withLock { $0 = nil }
        link.invalidate()
        lastCommit?.waitUntilScheduled()
        lastCommit = nil
        cleanUp()
    }

    private func makeLink() -> CAMetalDisplayLink {
        let link = CAMetalDisplayLink(metalLayer: layer)
        link.preferredFrameRateRange = frameRates
        link.preferredFrameLatency = 1
        link.delegate = self
        link.add(to: .current, forMode: .default)
        return link
    }

    func metalDisplayLink(_ link: CAMetalDisplayLink, needsUpdate update: CAMetalDisplayLink.Update) {
        guard wanted.load(ordering: .relaxed) else { return }
        let begun = CACurrentMediaTime(), time = update.targetPresentationTimestamp
        guard let cb = queue.makeCommandBuffer(), draw(into: update.drawable.texture, at: time, with: cb) else { return }
        cb.addCompletedHandler { [weak self] cb in
            let gpu = cb.gpuEndTime - cb.gpuStartTime
            self?.recorded.withLock {
                $0.gpuMost = max($0.gpuMost, gpu)
                $0.gpuSum += gpu
            }
        }
        let isSent = sending.withLock { _ in
            guard wanted.load(ordering: .relaxed) else { return false }
            cb.present(update.drawable)
            cb.commit()
            return true
        }
        guard isSent else { return }
        lastCommit = cb
        let spent = CACurrentMediaTime() - begun, frame = link.preferredFrameRateRange.preferred.map { 1 / Double($0) } ?? 1 / 60
        recorded.withLock { r in
            if r.frames == 0 { r.first = time } else {
                let gap = time - r.last
                r.gap = max(r.gap, gap)
                if gap > max(frame, 1.0 / 60) * 1.5 { r.late += 1 }
            }
            r.last = time
            r.frames += 1
            r.encodeMost = max(r.encodeMost, spent)
            r.encodeSum += spent
        }
    }
}
#endif
